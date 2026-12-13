use oxp_clink::{
    protocol::AuthIdentity, ClinkAddresses, ClinkListener, ClinkOutput, ClinkState, PinProvider,
    Result, StaticClinkLink, TrustStore,
};
use oxp_core::model::{
    ControlEvent, Origin, OutputCapabilities, OutputSink, OutputStats, SessionPhase, SessionState,
    VideoCodec, VideoFormat, VideoFrame,
};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    ffi::{c_char, CStr},
    fs::{self, OpenOptions},
    io::{self, Write},
    net::Ipv4Addr,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    slice,
    sync::{Arc, Condvar, Mutex},
    time::Duration,
};

const SESSION_ID: i64 = 1;

struct Session {
    output: ClinkOutput,
    events: Arc<Events>,
}

#[derive(Default)]
struct Events {
    queue: Mutex<VecDeque<Vec<u8>>>,
    pairing: Mutex<Pairing>,
    reply_ready: Condvar,
}

#[derive(Default)]
struct Pairing {
    pending: bool,
    cancelled: bool,
    reply: Option<String>,
}

impl Events {
    fn emit(&self, value: Value) {
        let mut queue = self.queue.lock().unwrap();
        if queue.len() == 128 {
            queue.pop_front();
        }
        queue.push_back(value.to_string().into_bytes());
    }

    fn ask(&self, kind: &str) -> Option<String> {
        let mut pairing = self.pairing.lock().unwrap();
        if pairing.cancelled {
            return None;
        }
        pairing.pending = true;
        self.emit(json!({"type": kind}));
        let (mut pairing, _) = self
            .reply_ready
            .wait_timeout_while(pairing, Duration::from_secs(120), |p| {
                p.reply.is_none() && !p.cancelled
            })
            .unwrap();
        pairing.pending = false;
        pairing.reply.take()
    }
}

impl PinProvider for Events {
    fn request_pin(&self, _: &str) -> Option<String> {
        self.ask("pin")
            .filter(|s| s.len() == 6 && s.bytes().all(|b| b.is_ascii_digit()))
    }

    fn confirm_pairing(&self, _: &str) -> bool {
        self.ask("confirm").as_deref() == Some("approve")
    }

    fn pin_incorrect(&self, _: &str) {
        self.emit(json!({"type": "pin-incorrect"}));
    }

    fn cancel(&self) {
        self.pairing.lock().unwrap().cancelled = true;
        self.reply_ready.notify_all();
    }
}

impl ClinkListener for Events {
    fn state(&self, state: ClinkState) {
        self.emit(json!({"type": "state", "value": format!("{state:?}")}));
    }

    fn error(&self, error: &str) {
        let message: String = error.chars().take(240).collect();
        self.emit(json!({"type": "error", "message": message}));
    }
}

impl OutputSink for Events {
    fn capabilities(&self, _: OutputCapabilities) {}
    fn stats(&self, _: OutputStats) {}
    fn request_restart(&self, _: Origin) {
        self.emit(json!({"type": "keyframe"}));
    }

    fn control(&self, event: ControlEvent) {
        match event {
            ControlEvent::Touch {
                screen: 0,
                contacts,
                ..
            } => self.emit(json!({
                "type": "touch",
                "points": contacts.iter().filter(|p| p.pressed)
                    .map(|p| json!([p.id, p.x, p.y])).collect::<Vec<_>>(),
            })),
            ControlEvent::Key {
                code, down: true, ..
            } => {
                self.emit(json!({"type": "key", "code": code.wire_code()}));
            }
            ControlEvent::KeyFrameRequest { screen: 0, .. } => {
                self.emit(json!({"type": "keyframe"}));
            }
            _ => {}
        }
    }
}

struct FileTrust(PathBuf);

fn read(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn write(path: &Path, data: &[u8]) -> io::Result<()> {
    let stage = path.with_extension("tmp");
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&stage)?;
    file.write_all(data)?;
    file.sync_all()?;
    fs::rename(stage, path)
}

impl FileTrust {
    fn peer(&self, id: &str) -> Result<PathBuf> {
        let address: Ipv4Addr = id.parse()?;
        Ok(self.0.join(format!("peer-{address}.bin")))
    }
}

impl TrustStore for FileTrust {
    fn load_identity(&self) -> Result<Option<AuthIdentity>> {
        let Some(bytes) = read(&self.0.join("identity.bin"))? else {
            return Ok(None);
        };
        let length = usize::from(*bytes.first().ok_or("Missing CarLink identity")?);
        let private = bytes.get(1..1 + length).ok_or("Invalid CarLink identity")?;
        Ok(Some(AuthIdentity::new(private, &bytes[1 + length..])?))
    }

    fn save_identity(&self, identity: &AuthIdentity) -> Result<()> {
        let private = identity.pkcs8()?;
        let mut bytes = vec![u8::try_from(private.len())?];
        bytes.extend(private);
        bytes.extend(identity.public_key());
        Ok(write(&self.0.join("identity.bin"), &bytes)?)
    }

    fn load_peer_key(&self, id: &str) -> Result<Option<Vec<u8>>> {
        Ok(read(&self.peer(id)?)?)
    }

    fn save_peer_key(&self, id: &str, key: &[u8]) -> Result<()> {
        Ok(write(&self.peer(id)?, key)?)
    }

    fn forget_peer(&self, id: &str) -> Result<()> {
        match fs::remove_file(self.peer(id)?) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => Ok(result?),
        }
    }
}

fn start(head_unit: &str, local: &str, trust_dir: &Path) -> Result<Session> {
    fs::create_dir_all(trust_dir)?;
    let events = Arc::new(Events::default());
    let link = Arc::new(StaticClinkLink(ClinkAddresses::new(
        head_unit.parse()?,
        local.parse()?,
    )));
    let output = ClinkOutput::new(link, events.clone(), Arc::new(FileTrust(trust_dir.into())))?
        .with_listener(events.clone());
    output.open(events.clone())?;
    output.on_session(&SessionState {
        id: SESSION_ID,
        phase: SessionPhase::Active,
        reason: None,
    });
    Ok(Session { output, events })
}

// Swift calls every entry point on its receiver queue. The Rust workers only share Events.
#[no_mangle]
unsafe extern "C" fn cw_clink_open(
    head_unit: *const c_char,
    local: *const c_char,
    directory: *const c_char,
) -> *mut Session {
    let session = (|| {
        let head = CStr::from_ptr(head_unit).to_str()?;
        let local = CStr::from_ptr(local).to_str()?;
        let dir = CStr::from_ptr(directory).to_str()?;
        start(head, local, Path::new(dir))
    })();
    session.map_or(std::ptr::null_mut(), |session| {
        Box::into_raw(Box::new(session))
    })
}

#[no_mangle]
unsafe extern "C" fn cw_clink_format(
    session: &Session,
    config: *const u8,
    length: usize,
    fps: u32,
) -> bool {
    let bytes = slice::from_raw_parts(config, length);
    match VideoFormat::create(0, VideoCodec::H264, Arc::from(bytes), Some(fps.into())) {
        Ok(format) => {
            session.output.on_video_format(0, Some(Arc::new(format)));
            true
        }
        Err(_) => false,
    }
}

#[no_mangle]
unsafe extern "C" fn cw_clink_video(
    session: &Session,
    bytes: *const u8,
    length: usize,
    pts: i64,
    key: bool,
) {
    session.output.on_video_frame(VideoFrame {
        data: Arc::from(slice::from_raw_parts(bytes, length)),
        screen: 0,
        session: SESSION_ID,
        pts_us: pts,
        key_frame: key,
        received_at_nanos: oxp_core::monotonic_nanos(),
    });
}

#[no_mangle]
unsafe extern "C" fn cw_clink_poll(session: &Session, target: *mut u8, capacity: usize) -> usize {
    let Some(event) = session.events.queue.lock().unwrap().pop_front() else {
        return 0;
    };
    if event.len() > capacity {
        return 0;
    }
    std::ptr::copy_nonoverlapping(event.as_ptr(), target, event.len());
    event.len()
}

#[no_mangle]
unsafe extern "C" fn cw_clink_reply(session: &Session, value: *const c_char) {
    let mut pairing = session.events.pairing.lock().unwrap();
    if pairing.pending && !pairing.cancelled && pairing.reply.is_none() {
        pairing.reply = Some(CStr::from_ptr(value).to_string_lossy().into_owned());
        session.events.reply_ready.notify_all();
    }
}

#[no_mangle]
unsafe extern "C" fn cw_clink_close(session: *mut Session) {
    let session = Box::from_raw(session);
    session.events.cancel();
    session.output.close();
    session.output.await_closed(Duration::from_secs(3));
}
