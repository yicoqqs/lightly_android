use super::{enqueue_existing, parse_content_range, quark, save, DownloadQueue, Shared, Task};
use reqwest::blocking::Client;
use reqwest::header::{CONTENT_RANGE, ETAG, IF_RANGE, LAST_MODIFIED, RANGE};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;
use std::thread;
use std::time::Duration;

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct Source {
    pub url: String,
    pub file: quark::File,
    #[serde(default)]
    pub skip_content_verification: bool,
}

impl Source {
    pub(super) fn different_file(&self, task: &Task) -> bool {
        self.url != task.source
            || task
                .quark_file
                .as_ref()
                .is_none_or(|file| file.id != self.file.id)
    }

    pub(super) fn needs_content_verification(&self, task: &Task) -> bool {
        !self.skip_content_verification && task.completed > 0 && self.different_file(task)
    }
}

pub(super) fn can_skip_verification(task: &Task) -> bool {
    matches!(task.status.as_str(), "waiting" | "active")
        && task.range_supported
        && !task.segments.is_empty()
        && task
            .quark_recovery
            .as_ref()
            .is_some_and(|source| source.needs_content_verification(task))
}

pub(super) fn rpc(
    method: &str,
    params: &[Value],
    task: &mut Task,
    state_dir: &Path,
    queue: &mut DownloadQueue,
) -> Result<Value, String> {
    if method == "skipQuarkSourceVerification" {
        if !can_skip_verification(task) {
            return Ok(json!(false));
        }
        let mut updated = task.clone();
        if let Some(source) = updated.quark_recovery.as_mut() {
            source.skip_content_verification = true;
        }
        enqueue_existing(&mut updated, queue);
        save(&updated, state_dir)?;
        *task = updated;
        return Ok(json!(true));
    }
    let file = task
        .quark_file
        .as_ref()
        .filter(|file| !file.personal)
        .ok_or("该任务不是夸克分享下载")?;
    if !matches!(task.status.as_str(), "error" | "paused") {
        return Err("请暂停任务后再更新下载源".into());
    }
    if method == "getQuarkRecoveryInfo" {
        return Ok(json!({
            "source": task.source, "revision": task.generation, "id": file.id,
            "size": if task.total > 0 { task.total } else { file.size },
            "name": file.name,
            "directory": file.directory,
        }));
    }
    if params.first().and_then(Value::as_u64) != Some(task.generation) {
        return Err("下载任务已发生变化，请重新操作".into());
    }

    let mut updated = task.clone();
    if method == "markQuarkShareFileMissing" {
        updated.status = "error".to_string();
        updated.error = "原文件已失效，请更换下载源".to_string();
        updated.quark_recovery = None;
        updated.generation += 1;
    } else {
        let url = params
            .get(1)
            .and_then(Value::as_str)
            .filter(|url| quark::share_id(url).is_some())
            .ok_or("无效的夸克分享链接")?;
        let replacement: quark::File =
            serde_json::from_value(params.get(2).ok_or("缺少下载源信息")?.clone())
                .map_err(|_| "无效的夸克分享文件信息")?;
        if replacement.personal
            || replacement.id.is_empty()
            || replacement.token.is_empty()
            || replacement.session.is_empty()
        {
            return Err("夸克分享文件信息不完整".into());
        }
        let expected_size = if task.total > 0 {
            task.total
        } else {
            file.size
        };
        if expected_size > 0 && replacement.size != expected_size {
            return Err("新下载源的文件大小不同，请新建下载".into());
        }
        updated.quark_recovery = Some(Source {
            url: url.to_string(),
            file: replacement,
            skip_content_verification: params.get(3).and_then(Value::as_bool) == Some(true),
        });
        enqueue_existing(&mut updated, queue);
    }
    save(&updated, state_dir)?;
    *task = updated;
    Ok(json!(task.gid))
}

fn completed_ranges(original: &Task) -> Result<Vec<(u64, u64)>, String> {
    let mut ranges: Vec<(u64, u64)> = original
        .segments
        .iter()
        .filter(|segment| segment.done > 0)
        .map(|segment| {
            let end = segment
                .start
                .checked_add(segment.done)
                .filter(|end| *end <= original.total && *end - 1 <= segment.end)
                .ok_or("原任务的断点记录无效，请新建下载")?;
            Ok((segment.start, end))
        })
        .collect::<Result<_, &str>>()?;
    ranges.sort_unstable();
    let mut prefixes: Vec<(u64, u64)> = Vec::new();
    let mut completed = 0_u64;
    for (start, end) in ranges {
        completed = completed
            .checked_add(end - start)
            .ok_or("原任务的断点记录无效")?;
        if let Some(last) = prefixes.last_mut() {
            if start < last.1 {
                return Err("原任务的断点记录重叠，请新建下载".into());
            }
            if start == last.1 {
                last.1 = end;
                continue;
            }
        }
        prefixes.push((start, end));
    }
    if completed != original.completed {
        return Err("原任务的断点记录不完整，请新建下载".into());
    }

    Ok(prefixes)
}

fn open_part(original: &Task, ranges: &[(u64, u64)]) -> Result<File, String> {
    let file = File::open(&original.part_path).map_err(|_| "无法读取原任务的临时文件")?;
    let expected_end = ranges.last().ok_or("原任务的断点记录不完整")?.1;
    if file
        .metadata()
        .map_err(|_| "无法读取原任务的临时文件")?
        .len()
        < expected_end
    {
        return Err("原任务的临时文件不完整".into());
    }
    Ok(file)
}

pub(super) fn check_part(original: &Task) -> Result<(), String> {
    open_part(original, &completed_ranges(original)?).map(drop)
}

pub(super) fn verify_ranges(
    task: &Shared,
    generation: u64,
    original: &Task,
    http: &Client,
    download: &quark::Download,
) -> Result<Option<String>, String> {
    compare_ranges(task,generation,original,http,Some(download))
}

pub(super) fn compare_ranges(task:&Shared,generation:u64,original:&Task,http:&Client,download:Option<&quark::Download>)->Result<Option<String>,String>{
    const INITIAL_REQUEST_BYTES: u64 = 8 * 1024 * 1024;
    const MIN_REQUEST_BYTES: u64 = 256 * 1024;
    let prefixes = completed_ranges(original)?;
    let mut part = open_part(original, &prefixes)?;
    let (mut local, mut remote) = (vec![0_u8; 512 * 1024], vec![0_u8; 512 * 1024]);
    let mut validator: Option<Option<String>> = None;
    let mut request_bytes = INITIAL_REQUEST_BYTES;
    let mut verified = 0;
    for (mut offset, end) in prefixes {
        part.seek(SeekFrom::Start(offset))
            .map_err(|_| "无法读取原任务的临时文件")?;
        let mut failures = 0;
        while offset < end {
            report_verified(task, generation, verified)?;
            let requested_end = offset + request_bytes.min(end - offset) - 1;
            let mut request = super::request_source(http,&original.source,download)
                .timeout(Duration::from_secs(30))
                .header(RANGE, format!("bytes={offset}-{requested_end}"));
            if let Some(Some(value)) = &validator {
                request = request.header(IF_RANGE, value);
            }
            let mut response = match request.send() {
                Ok(response) => response,
                Err(error) => {
                    retry_read(&mut failures, &error.without_url().to_string())?;
                    continue;
                }
            };
            let status = response.status();
            match status.as_u16() {
                206 => (),
                401 | 403 => return Err(format!("新下载源的校验请求被拒绝（HTTP {status}）")),
                408 | 429 | 500..=599 => {
                    retry_read(&mut failures, &format!("HTTP {status}"))?;
                    continue;
                }
                _ => {
                    return Err(format!(
                        "新下载源未返回分段数据（HTTP {status}），无法安全续传"
                    ))
                }
            }
            let actual = response
                .headers()
                .get(CONTENT_RANGE)
                .and_then(|value| value.to_str().ok())
                .and_then(parse_content_range);
            let Some((start, last, total)) = actual else {
                return Err("新下载源返回了无效的分段范围，无法安全续传".into());
            };
            if start != offset
                || !(start..=requested_end).contains(&last)
                || total != original.total
            {
                return Err("新下载源返回的分段范围不匹配，无法安全续传".into());
            }
            let current = response
                .headers()
                .get(ETAG)
                .or_else(|| response.headers().get(LAST_MODIFIED))
                .and_then(|value| value.to_str().ok())
                .map(str::to_string);
            if let Some(previous) = &validator {
                if *previous != current {
                    return Err("校验期间新下载源的文件版本已变化".into());
                }
            } else {
                validator = Some(current);
            }
            if last < requested_end {
                request_bytes = last - start + 1;
            }
            while offset <= last {
                report_verified(task, generation, verified)?;
                let length = (last - offset + 1).min(remote.len() as u64) as usize;
                let count = match response.read(&mut remote[..length]) {
                    Ok(count) if count > 0 => count,
                    result => {
                        let reason = match result {
                            Err(error) if error.kind() == io::ErrorKind::TimedOut => "读取响应超时",
                            _ => "响应在分段数据读完前中断",
                        };
                        retry_read(&mut failures, reason)?;
                        if request_bytes > MIN_REQUEST_BYTES {
                            request_bytes = (request_bytes / 2).max(MIN_REQUEST_BYTES);
                        }
                        break;
                    }
                };
                part.read_exact(&mut local[..count])
                    .map_err(|_| "原任务的临时文件不完整")?;
                if local[..count] != remote[..count] {
                    return Err("新下载源的内容与已下载的数据不同，请新建下载".into());
                }
                offset += count as u64;
                verified += count as u64;
                failures = 0;
            }
        }
    }
    report_verified(task, generation, verified)?;
    Ok(validator.flatten())
}

fn retry_read(failures: &mut u32, reason: &str) -> Result<(), String> {
    *failures += 1;
    if *failures >= 4 {
        return Err(format!("已重试，仍无法读取新下载源的校验数据（{reason}）"));
    }
    thread::sleep(Duration::from_millis(250 * (1 << (*failures - 1))));
    Ok(())
}

pub(super) fn report_verified(task: &Shared, generation: u64, verified: u64) -> Result<(), String> {
    let mut current = task.lock().map_err(|error| error.to_string())?;
    if current.status != "active" || current.generation != generation {
        return Err("已停止校验新下载源".into());
    }
    current.verified_source_bytes = verified;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::sync::{Arc, Mutex};
    use std::thread;
    use tiny_http::{Header, Response, Server};

    fn replacement_server(
        ranges: Vec<(&'static str, &'static str, &'static [u8])>,
    ) -> (quark::Download, thread::JoinHandle<()>) {
        let server = Server::http("127.0.0.1:0").unwrap();
        let download = quark::Download::with_headers(
            format!("http://{}/replacement", server.server_addr())
                .parse()
                .unwrap(),
            None,
            "test",
            "http://localhost/".to_string(),
        );
        let responder = thread::spawn(move || {
            for (range, content_range, data) in ranges {
                let request = server
                    .recv_timeout(Duration::from_secs(5))
                    .unwrap()
                    .unwrap();
                assert_eq!(
                    request
                        .headers()
                        .iter()
                        .find(|h| h.field.equiv("Range"))
                        .unwrap()
                        .value
                        .as_str(),
                    range
                );
                request
                    .respond(
                        Response::from_data(data)
                            .with_status_code(206)
                            .with_header(
                                Header::from_bytes("Content-Range", content_range).unwrap(),
                            )
                            .with_header(Header::from_bytes("ETag", "\"replacement\"").unwrap()),
                    )
                    .unwrap();
            }
        });
        (download, responder)
    }

    fn original_task(name: &str, data: &[u8], segments: Value) -> Task {
        let part = std::env::temp_dir().join(format!(
            "lightly-quark-{}-{name}.clear-part",
            std::process::id(),
        ));
        fs::write(&part, data).unwrap();
        serde_json::from_value(json!({
            "gid":"http-test", "source":"https://pan.quark.cn/s/original",
            "dir":".", "connections":1, "status":"active", "filename":"video.mkv",
            "output_path":"video.mkv", "part_path":part, "total":8, "completed":4,
            "speed":0, "range_supported":true, "validator":null, "generation":1,
            "segments":segments,
            "error":""
        }))
        .unwrap()
    }

    #[test]
    fn replacement_compares_downloaded_ranges_without_touching_the_partial_file() {
        let (download, responder) = replacement_server(vec![
            ("bytes=0-1", "bytes 0-1/8", b"ab"),
            ("bytes=5-6", "bytes 5-6/8", b"XY"),
        ]);
        let original = original_task(
            "mismatch",
            b"ab\0\0\0fg",
            json!([{"start":0,"end":4,"done":2},{"start":5,"end":7,"done":2}]),
        );
        let task = Arc::new(Mutex::new(original.clone()));
        let result = verify_ranges(&task, 1, &original, &Client::new(), &download);
        responder.join().unwrap();
        let saved = fs::read(&original.part_path).unwrap();
        fs::remove_file(&original.part_path).unwrap();
        assert!(result.unwrap_err().contains("与已下载的数据不同"));
        assert_eq!(saved, b"ab\0\0\0fg");
        assert_eq!(task.lock().unwrap().source, original.source);
    }

    #[test]
    fn replacement_retries_from_the_last_verified_byte_after_a_short_response() {
        let (download, responder) = replacement_server(vec![
            ("bytes=0-3", "bytes 0-3/8", b"ab"),
            ("bytes=2-3", "bytes 2-2/8", b"c"),
            ("bytes=3-3", "bytes 3-3/8", b"d"),
        ]);
        let original = original_task(
            "short-response",
            b"abcd",
            json!([{"start":0,"end":7,"done":4}]),
        );
        let task = Arc::new(Mutex::new(original.clone()));
        let result = verify_ranges(&task, 1, &original, &Client::new(), &download);
        responder.join().unwrap();
        let saved = fs::read(&original.part_path).unwrap();
        fs::remove_file(&original.part_path).unwrap();
        assert_eq!(result.unwrap(), Some("\"replacement\"".to_owned()));
        assert_eq!(saved, b"abcd");
        assert_eq!(task.lock().unwrap().verified_source_bytes, 4);
    }

    #[test]
    fn direct_resume_requeues_a_verifying_task_and_preserves_the_partial_file() {
        let mut task = original_task("direct", b"abcd", json!([{"start":0,"end":7,"done":4}]));
        task.quark_recovery = Some(
            serde_json::from_value(json!({
                "url":"https://pan.quark.cn/s/replacement",
                "file":{"id":"new","name":"video.mkv","size":8}
            }))
            .unwrap(),
        );
        let directory =
            std::env::temp_dir().join(format!("lightly-quark-direct-{}", std::process::id()));
        fs::create_dir(&directory).unwrap();
        let mut queue = DownloadQueue {
            limit: 1,
            last_order: 0,
        };
        assert!(can_skip_verification(&task));
        assert_eq!(
            rpc(
                "skipQuarkSourceVerification",
                &[],
                &mut task,
                &directory,
                &mut queue
            )
            .unwrap(),
            json!(true)
        );
        let state_file = directory.join("http-test.json");
        let saved: Task = serde_json::from_slice(&fs::read(&state_file).unwrap()).unwrap();
        fs::remove_file(state_file).unwrap();
        fs::remove_dir(directory).unwrap();

        assert_eq!(task.status, "waiting");
        assert_eq!(task.generation, 2);
        assert_eq!(task.completed, 4);
        assert!(!can_skip_verification(&task));
        assert!(saved.quark_recovery.unwrap().skip_content_verification);
        check_part(&task).unwrap();
        let (download, responder) = replacement_server(vec![("bytes=0-0", "bytes 0-0/8", b"z")]);
        crate::probe(&mut task, &Client::new(), Some(&download)).unwrap();
        responder.join().unwrap();
        assert_eq!(task.validator.as_deref(), Some("\"replacement\""));
        assert_eq!(fs::read(&task.part_path).unwrap(), b"abcd");
        fs::remove_file(&task.part_path).unwrap();
    }
}
