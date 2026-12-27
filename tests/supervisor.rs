//! Loads `maki-monitor` and this package into one real `maki-lua` host, the
//! way maki loads two installed packages.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::Arc;
use std::time::{Duration, Instant};

use maki_agent::tools::ToolRegistry;
use maki_lua::agent_autocmd::HostEvent;
use maki_lua::{PluginHost, PluginPermissions, UiAction};
use serde_json::json;

const MAILBOX_WAIT: Duration = Duration::from_secs(15);

fn monitor_package_dir() -> PathBuf {
    if let Ok(dir) = std::env::var("MAKI_MONITOR_PACKAGE_DIR") {
        return PathBuf::from(dir);
    }
    let sibling = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .join("amirfr3-maki-monitor");
    assert!(
        sibling.join("plugin.toml").exists(),
        "set MAKI_MONITOR_PACKAGE_DIR to the maki-monitor package"
    );
    sibling
}

fn manifest_permissions(root: &Path) -> PluginPermissions {
    let manifest =
        fs::read_to_string(root.join("plugin.toml")).expect("plugin.toml should be readable");
    let mut section = "";
    let mut names = Vec::new();
    for line in manifest.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            section = line;
        } else if section == "[permissions]"
            && let Some((key, value)) = line.split_once('=')
            && value.trim() == "true"
        {
            names.push(key.trim());
        }
    }
    PluginPermissions::from_approved(names)
}

fn isolate_env() {
    use std::sync::Once;
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        if std::env::var_os("MAKI_MONITOR_STATE_ROOT").is_some() {
            return;
        }
        let base = tempfile::TempDir::new().unwrap();
        let root = base.path().to_path_buf();
        std::mem::forget(base);
        let state = root.join("state");
        let config = root.join("config");
        fs::create_dir_all(state.join("supervisor")).unwrap();
        fs::create_dir_all(config.join("lua")).unwrap();
        unsafe {
            std::env::set_var("MAKI_MONITOR_STATE_ROOT", &state);
            std::env::set_var("MAKI_MONITOR_CONFIG_ROOT", &config);
        }
    });
}

struct Roots {
    state: PathBuf,
    _tmp: tempfile::TempDir,
}

fn test_roots() -> Roots {
    let tmp = tempfile::TempDir::new().unwrap();
    let state = tmp.path().join("state");
    let config = tmp.path().join("config");
    fs::create_dir_all(state.join("supervisor")).unwrap();
    fs::create_dir_all(state.join("watch")).unwrap();
    fs::create_dir_all(config.join("lua")).unwrap();
    unsafe {
        std::env::set_var("MAKI_MONITOR_STATE_ROOT", &state);
        std::env::set_var("MAKI_MONITOR_CONFIG_ROOT", &config);
    }
    let _ = config;
    Roots {
        state,
        _tmp: tmp,
    }
}

fn pair_host() -> (Arc<ToolRegistry>, PluginHost) {
    isolate_env();
    let reg = Arc::new(ToolRegistry::new());
    let host = PluginHost::new(Arc::clone(&reg)).unwrap();
    let monitor = monitor_package_dir();
    host.load_package(
        "monitor",
        &monitor,
        manifest_permissions(&monitor),
        Default::default(),
    )
    .unwrap();
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    host.load_package(
        "maki-supervisor",
        root,
        manifest_permissions(root),
        Default::default(),
    )
    .unwrap();
    (reg, host)
}

fn poll_until<T>(deadline_msg: &str, mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + MAILBOX_WAIT;
    loop {
        if let Some(found) = f() {
            return found;
        }
        assert!(Instant::now() < deadline, "{deadline_msg}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn now_unix() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs()
}

fn write_json(path: &Path, value: serde_json::Value) {
    fs::write(path, serde_json::to_string(&value).unwrap()).unwrap();
}

fn fire_focus(host: &PluginHost, sid: &str) {
    host.event_handle().fire(
        Some(&sid),
        HostEvent::SessionFocusChanged {
            previous_session_id: None,
        },
    );
}

fn fire_turn_end(host: &PluginHost, sid: &str, context_size: u32) {
    let usage = maki_providers::TokenUsage::default();
    host.event_handle().fire(
        Some(&sid),
        HostEvent::TurnEnd {
            reason: "end_turn",
            usage: &usage,
            cost: None,
            list_cost: None,
            context_size,
            context_window: 200000,
            num_turns: 1,
        },
    );
}

fn claimed_texts(mailbox: &maki_agent::SessionMailbox) -> Vec<String> {
    mailbox
        .claim_wake()
        .iter()
        .filter_map(|m| m.first_text_content().map(|t| t.to_string()))
        .collect()
}

fn poll_wake_text(mailbox: &maki_agent::SessionMailbox, needle: &str) -> String {
    poll_until("the expected wake never reached the session mailbox", || {
        claimed_texts(mailbox)
            .into_iter()
            .find(|t| t.contains(needle))
    })
}

fn supervisor_registry(sid: &str, watch_until: u64) -> serde_json::Value {
    json!({
        "run": "r1",
        "owner_session": sid,
        "status": "running",
        "watch_until": watch_until,
        "agents": [{
            "pane": "p1",
            "name": "agent-a",
            "status": "working",
            "nudges": 0,
            "turn_started": now_unix(),
        }],
    })
}

/// A stand-in watcher process: its command line contains the exact string
/// the probe searches for, `sup_watch.py --registry <path>`.
fn spawn_fake_watcher(reg_path: &Path) -> Child {
    let dir = tempfile::TempDir::new().unwrap();
    let script = dir.path().join("sup_watch.py");
    fs::write(&script, "import time\ntime.sleep(60)\n").unwrap();
    let child = Command::new("python3")
        .arg(&script)
        .arg("--registry")
        .arg(reg_path)
        .spawn()
        .expect("python3 should start the fake watcher");
    std::mem::forget(dir);
    std::thread::sleep(Duration::from_millis(250));
    child
}

#[test]
fn supervisor_plugin_registers_tools_and_commands() {
    let (reg, host) = pair_host();
    for name in ["supervisor_session", "supervisor_judge"] {
        assert!(reg.has(name), "tool {name} should register");
    }
    let names: Vec<String> = host
        .command_reader()
        .load()
        .commands
        .iter()
        .map(|c| c.name.to_string())
        .collect();
    for name in [
        "/supervisor",
        "/supervisor-stop",
        "/supervisor-status",
        "/supervisor-ignore",
        "/monitor-status",
    ] {
        assert!(names.iter().any(|n| n == name), "missing {name}: {names:?}");
    }
}

#[test]
fn a_quiet_supervisor_record_with_a_dead_watcher_wakes_on_focus() {
    let roots = test_roots();
    let (_reg, host) = pair_host();
    let session = maki_storage::id::MakiId::generate();
    let mailbox = maki_agent::SessionMailbox::register(session);
    let sid = session.to_string();
    let now = now_unix();
    write_json(
        &roots.state.join("supervisor/run1.json"),
        supervisor_registry(&sid, now + 300),
    );

    fire_focus(&host, &sid);
    let text = poll_wake_text(&mailbox, "[supervisor_gate]");
    assert!(text.contains("agent-a"), "got: {text}");
    host.event_handle()
        .end_session(session, maki_lua::SessionEndReason::Shutdown);
}

#[test]
fn a_live_watcher_keeps_it_quiet_and_the_stamp_lapse_wakes_from_the_timer() {
    let roots = test_roots();
    let (_reg, host) = pair_host();
    let session = maki_storage::id::MakiId::generate();
    let mailbox = maki_agent::SessionMailbox::register(session);
    let sid = session.to_string();
    let now = now_unix();
    let reg_path = roots.state.join("supervisor/run1.json");
    write_json(&reg_path, supervisor_registry(&sid, now + 2));
    let mut watcher = spawn_fake_watcher(&reg_path);

    fire_focus(&host, &sid);
    std::thread::sleep(Duration::from_millis(400));
    assert!(
        mailbox.claim_wake().is_empty(),
        "a live watcher must keep the supervisor record quiet"
    );

    watcher.kill().unwrap();
    watcher.wait().unwrap();
    let text = poll_wake_text(&mailbox, "[supervisor_gate]");
    assert!(text.contains("agent-a"), "got: {text}");
    host.event_handle()
        .end_session(session, maki_lua::SessionEndReason::Shutdown);
}

#[test]
fn a_high_context_supervisor_session_is_retired_by_the_renewal_layer() {
    let roots = test_roots();
    let (_reg, host) = pair_host();
    let session = maki_storage::id::MakiId::generate();
    let mailbox = maki_agent::SessionMailbox::register(session);
    let sid = session.to_string();
    write_json(
        &roots.state.join("supervisor/run1.json"),
        supervisor_registry(&sid, 0),
    );

    fire_turn_end(&host, &sid, 250000);
    std::thread::sleep(Duration::from_millis(400));
    assert!(
        mailbox.claim_wake().is_empty(),
        "a high-context supervisor session must be retired, not woken"
    );

    fire_turn_end(&host, &sid, 1000);
    std::thread::sleep(Duration::from_millis(300));
    assert!(
        mailbox.claim_wake().is_empty(),
        "a retired session stays skipped on later turn ends"
    );
    host.event_handle()
        .end_session(session, maki_lua::SessionEndReason::Shutdown);
}

#[test]
fn a_high_context_session_without_a_supervisor_run_is_still_checked() {
    let roots = test_roots();
    let (_reg, host) = pair_host();
    let session = maki_storage::id::MakiId::generate();
    let mailbox = maki_agent::SessionMailbox::register(session);
    let sid = session.to_string();
    let now = now_unix();
    write_json(
        &roots.state.join("watch/beside.json"),
        json!({
            "key": "beside",
            "owner_session": sid,
            "updated": now,
            "summary": "watch beside supervisor",
        }),
    );

    fire_turn_end(&host, &sid, 250000);
    let text = poll_wake_text(&mailbox, "watch beside supervisor");
    assert!(text.contains("watch beside supervisor"), "got: {text}");
    host.event_handle()
        .end_session(session, maki_lua::SessionEndReason::Shutdown);
}

#[test]
fn monitor_release_supervisor_key_marks_the_registry_stopped() {
    let roots = test_roots();
    let (_reg, mut host) = pair_host();
    let session = maki_storage::id::MakiId::generate();
    let sid = session.to_string();
    let path = roots.state.join("supervisor/mon.json");
    write_json(&path, supervisor_registry(&sid, 0));
    let mut ui = host.take_ui_action_rx().expect("ui receiver");
    host.event_handle().run_command(
        Arc::from("monitor"),
        Arc::from("/monitor-release"),
        "supervisor:r1".into(),
        0,
    );
    let flash = poll_until("the monitor release command never flashed", || {
        while let Ok(action) = ui.try_recv() {
            if let UiAction::Flash(msg) = action
                && msg.contains("released supervisor:r1")
            {
                return Some(msg);
            }
        }
        None
    });
    assert!(flash.contains("released supervisor:r1"), "got: {flash}");
    let raw = fs::read_to_string(&path).unwrap();
    assert!(raw.contains("\"status\":\"stopped\""), "got: {raw}");
    host.event_handle()
        .end_session(session, maki_lua::SessionEndReason::Shutdown);
}


#[test]
fn supervisor_does_not_load_without_monitor() {
    isolate_env();
    let reg = Arc::new(ToolRegistry::new());
    let host = PluginHost::new(Arc::clone(&reg)).unwrap();
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    host.load_package(
        "maki-supervisor",
        root,
        manifest_permissions(root),
        Default::default(),
    )
    .unwrap();
    assert!(!reg.has("supervisor_session"), "no supervisor tools without monitor");
    assert!(!reg.has("supervisor_judge"), "no supervisor tools without monitor");
    let names: Vec<String> = host
        .command_reader()
        .load()
        .commands
        .iter()
        .map(|c| c.name.to_string())
        .collect();
    assert!(
        !names.iter().any(|n| n.starts_with("/supervisor")),
        "no supervisor commands without monitor: {names:?}"
    );
}
