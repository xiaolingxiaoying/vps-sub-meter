//! Persistent separation of HTTP authorization and live proxy session draining.

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::config::{Config, EngineKind, VAR_DIR, WsProtocol};
use crate::secrets::{Secrets, SubscriptionNodeCredentials};
use crate::store;

const FILE: &str = "subscription-revocations.json";
pub const CORE_DIR: &str = "usr/local/lib/vps-sub-meter/revocable";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Pending,
    Complete,
}

#[derive(Default, Deserialize, Serialize)]
pub struct Revocations {
    credentials: BTreeMap<String, Status>,
}

impl Revocations {
    pub fn load(root: &Path) -> io::Result<Self> {
        let contents = store::read_no_follow(&root.join(VAR_DIR).join(FILE))?;
        serde_json::from_slice(&contents).map_err(io::Error::other)
    }

    pub fn initialize(root: &Path) -> io::Result<()> {
        match Self::load(root) {
            Ok(_) => Ok(()),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Self::default().save(root),
            Err(err) => Err(err),
        }
    }

    fn save(&self, root: &Path) -> io::Result<()> {
        let path = root.join(VAR_DIR).join(FILE);
        let bytes = serde_json::to_vec(self).map_err(io::Error::other)?;
        store::write_atomic_preserving_owner(&path, &bytes, 0o644)?;
        store::sync_parent(&path)
    }

    pub fn status(&self, id: &str) -> Option<Status> {
        self.credentials.get(id).copied()
    }

    pub fn has_pending(&self) -> bool {
        self.credentials
            .values()
            .any(|state| *state == Status::Pending)
    }
}

pub fn supported(config: &Config) -> bool {
    !config.argo.enabled
        || config
            .argo
            .ws_inbounds
            .iter()
            .all(|ws| ws.engine == EngineKind::Xray && ws.protocol == WsProtocol::Vless)
}

#[derive(Clone, Copy, clap::ValueEnum)]
pub enum Core {
    Xray,
    SingBox,
}

impl Core {
    pub fn name(self) -> &'static str {
        match self {
            Self::Xray => "xray",
            Self::SingBox => "sing-box",
        }
    }

    pub fn binary(self, root: &Path) -> PathBuf {
        root.join(CORE_DIR).join(self.name())
    }

    pub fn runtime_name(self) -> &'static str {
        match self {
            Self::Xray => "vsm-xray-credential",
            Self::SingBox => "vsm-sing-box-credential",
        }
    }

    pub fn socket(self, root: &Path) -> PathBuf {
        root.join("run")
            .join(self.runtime_name())
            .join("control.sock")
    }

    fn config(self) -> &'static str {
        match self {
            Self::Xray => store::XRAY_CONFIG_REL,
            Self::SingBox => store::SINGBOX_CONFIG_REL,
        }
    }

    pub fn prepare(self, root: &Path) -> io::Result<()> {
        let journal = Revocations::load(root)?;
        let bytes = store::read_no_follow(&root.join(self.config()))?;
        let mut document: Value = serde_json::from_slice(&bytes).map_err(io::Error::other)?;
        let inbounds = document["inbounds"]
            .as_array_mut()
            .ok_or_else(|| invalid("内核入站无效"))?;
        for inbound in inbounds {
            let (users, label) = match self {
                Self::Xray => (inbound.pointer_mut("/settings/clients"), "email"),
                Self::SingBox => (inbound.get_mut("users"), "name"),
            };
            if let Some(users) = users.and_then(Value::as_array_mut) {
                users.retain(|user| {
                    user[label]
                        .as_str()
                        .is_none_or(|id| journal.status(id).is_none())
                });
            }
        }
        let socket = self.socket(root);
        remove_stale_socket(&socket)?;
        let path = root
            .join("run")
            .join(self.runtime_name())
            .join("config.json");
        let bytes = serde_json::to_vec(&document).map_err(io::Error::other)?;
        store::write_atomic(&path, &bytes, 0o600)
    }
}

fn remove_stale_socket(path: &Path) -> io::Result<()> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(err),
    };
    if meta.is_dir() || meta.file_type().is_symlink() {
        return Err(invalid("控制套接字路径类型无效"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileTypeExt;
        if !meta.file_type().is_socket() {
            return Err(invalid("控制套接字路径必须为 Unix socket"));
        }
    }
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

pub fn configure_xray(root: &Path, document: &str) -> io::Result<String> {
    let mut document: Value = serde_json::from_str(document).map_err(io::Error::other)?;
    document["api"] = json!({
        "tag": "vsm-credential-api",
        "listen": Core::Xray.socket(root),
        "services": ["HandlerService"],
    });
    serde_json::to_string_pretty(&document).map_err(io::Error::other)
}

pub fn verify_controls(root: &Path, config: &Config) -> Result<(), String> {
    const PROBE_ID: &str = "00000000000000000000000000000000";
    const PROBE_UUID: &str = "00000000-0000-0000-0000-000000000000";
    for (enabled, tag) in [
        (config.nodes.vless_reality_pqc.enabled, "vless-reality-pqc"),
        (config.nodes.vless_xhttp_pqc.enabled, "vless-xhttp-pqc"),
    ] {
        if enabled {
            drain_xray(root, tag, PROBE_ID, PROBE_UUID)?;
        }
    }
    if config.argo.enabled {
        for ws in &config.argo.ws_inbounds {
            drain_xray(root, &format!("argo-{}", ws.id), PROBE_ID, PROBE_UUID)?;
        }
    }
    if config.any_singbox_enabled() {
        let data = singbox_request(root, "v1/capabilities", None)?;
        for (enabled, tag, protocol) in [
            (config.nodes.anytls_tcp.enabled, "anytls-tcp", "anytls"),
            (
                config.nodes.hysteria2_hop.enabled,
                "hysteria2-hop",
                "hysteria2",
            ),
            (config.nodes.tuic_bbr.enabled, "tuic-bbr", "tuic"),
        ] {
            if enabled && data[tag] != protocol {
                return Err(format!("sing-box 未报告 {tag} 的断连能力"));
            }
        }
    }
    Ok(())
}

fn invalid(reason: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, reason)
}

/// Revoke first on disk, then synchronously confirm every live core operation.
pub fn revoke(root: &Path, name: &str) -> Result<(), String> {
    let _lock = store::lock_exclusive(&root.join(VAR_DIR)).map_err(|err| err.to_string())?;
    if root.join(store::DEPLOYMENT_JOURNAL_REL).exists() {
        return Err("有尚未恢复的配置应用，请先执行 vsm recover".into());
    }
    let secrets = Secrets::load_or_default(root).map_err(|err| err.to_string())?;
    if !secrets.isolated_subscriptions {
        return Err("当前仍使用共享节点凭据".into());
    }
    let token = secrets
        .tokens
        .iter()
        .find(|token| token.name == name)
        .ok_or("未找到该名称的凭据")?;
    let credentials = token
        .node_credentials
        .as_ref()
        .ok_or("订阅缺少独立节点凭据")?;
    let config = store::applied_config(root)
        .map_err(|err| err.to_string())?
        .ok_or("尚未应用配置")?;
    let mut journal = Revocations::load(root).map_err(|err| err.to_string())?;
    if journal.status(&credentials.id) == Some(Status::Complete) {
        return Ok(());
    }
    journal
        .credentials
        .insert(credentials.id.clone(), Status::Pending);
    journal.save(root).map_err(|err| err.to_string())?;

    drain(root, &config, credentials)?;
    journal
        .credentials
        .insert(credentials.id.clone(), Status::Complete);
    journal.save(root).map_err(|err| err.to_string())
}

enum DrainTarget<'a> {
    Xray(&'a str),
    SingBox,
}

fn drain(
    root: &Path,
    config: &Config,
    credentials: &SubscriptionNodeCredentials,
) -> Result<(), String> {
    drain_with(config, credentials, |tag, target| match target {
        DrainTarget::Xray(uuid) => drain_xray(root, tag, &credentials.id, uuid),
        DrainTarget::SingBox => drain_singbox(root, tag, &credentials.id),
    })
}

// Try every enabled inbound. Report only tags, never raw control errors or credentials.
fn drain_with(
    config: &Config,
    credentials: &SubscriptionNodeCredentials,
    mut send: impl FnMut(&str, DrainTarget<'_>) -> Result<(), String>,
) -> Result<(), String> {
    let mut confirmed = 0;
    let mut failed = Vec::new();
    let mut attempt = |tag: &str, target: Option<DrainTarget<'_>>| {
        if target.is_some_and(|target| send(tag, target).is_ok()) {
            confirmed += 1;
        } else {
            failed.push(tag.to_owned());
        }
    };
    for (enabled, tag, uuid) in [
        (
            config.nodes.vless_reality_pqc.enabled,
            "vless-reality-pqc",
            credentials.reality_uuid.as_str(),
        ),
        (
            config.nodes.vless_xhttp_pqc.enabled,
            "vless-xhttp-pqc",
            credentials.xhttp_uuid.as_str(),
        ),
    ] {
        if enabled {
            attempt(tag, Some(DrainTarget::Xray(uuid)));
        }
    }
    if config.argo.enabled {
        for ws in &config.argo.ws_inbounds {
            let target = credentials
                .argo_uuids
                .get(&ws.id)
                .filter(|_| ws.engine == EngineKind::Xray && ws.protocol == WsProtocol::Vless)
                .map(|uuid| DrainTarget::Xray(uuid));
            attempt(&format!("argo-{}", ws.id), target);
        }
    }
    for (enabled, tag) in [
        (config.nodes.anytls_tcp.enabled, "anytls-tcp"),
        (config.nodes.hysteria2_hop.enabled, "hysteria2-hop"),
        (config.nodes.tuic_bbr.enabled, "tuic-bbr"),
    ] {
        if enabled {
            attempt(tag, Some(DrainTarget::SingBox));
        }
    }
    if failed.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "已停用下载，{confirmed} 个入站已确认，{} 待断连，请重试同名吊销",
            failed.join("、")
        ))
    }
}

fn drain_xray(root: &Path, tag: &str, id: &str, uuid: &str) -> Result<(), String> {
    if uuid.len() != 36
        || !uuid.bytes().enumerate().all(|(index, b)| {
            if [8, 13, 18, 23].contains(&index) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
    {
        return Err(format!("{tag} 的节点身份无效"));
    }
    let uuid = uuid.to_ascii_lowercase();
    let mut wire = uuid.clone();
    wire.replace_range(14..18, "0000");
    let fingerprint = store::hash_token(&uuid);
    let wire_fingerprint = store::hash_token(&wire);
    let socket = Core::Xray.socket(root);
    let output = Command::new(Core::Xray.binary(root))
        .args(["api", "drainuser", "-timeout=6"])
        .arg(format!("-server=unix://{}", socket.display()))
        .arg(format!("-tag={tag}"))
        .arg(format!("-email={id}"))
        .arg(format!("-fingerprint={fingerprint}"))
        .arg(format!("-wire-fingerprint={wire_fingerprint}"))
        .output()
        .map_err(|_| format!("无法连接 Xray 管理接口 ({tag})"))?;
    let acknowledgment = serde_json::from_slice::<Value>(&output.stdout).unwrap_or(Value::Null);
    if !output.status.success()
        || acknowledgment["drained"] != true
        || acknowledgment["email"] != id
        || acknowledgment["fingerprint"] != fingerprint
        || acknowledgment["wire_fingerprint"] != wire_fingerprint
    {
        return Err(format!("Xray 未确认断开 {tag} 的会话"));
    }
    Ok(())
}

fn drain_singbox(root: &Path, tag: &str, id: &str) -> Result<(), String> {
    let acknowledgment = singbox_request(
        root,
        "v1/revoke",
        Some(json!({"inbound":tag,"credential_id":id})),
    )?;
    if acknowledgment["revoked"] != true
        || acknowledgment["inbound"] != tag
        || acknowledgment["credential_id"] != id
    {
        return Err(format!("sing-box 未确认断开 {tag} 的会话"));
    }
    Ok(())
}

fn singbox_request(root: &Path, path: &str, payload: Option<Value>) -> Result<Value, String> {
    let mut cmd = Command::new("curl");
    cmd.args([
        "--disable",
        "--silent",
        "--fail",
        "--noproxy",
        "*",
        "--max-time",
        "7",
        "--unix-socket",
    ])
    .arg(Core::SingBox.socket(root));
    if let Some(payload) = payload {
        cmd.args([
            "--header",
            "Content-Type: application/json",
            "--data-binary",
        ])
        .arg(payload.to_string());
    } else {
        cmd.args([
            "--retry",
            "2",
            "--retry-all-errors",
            "--retry-max-time",
            "4",
        ]);
    }
    let output = cmd
        .arg(format!("http://localhost/{path}"))
        .output()
        .map_err(|_| "无法连接 sing-box 管理接口".to_string())?;
    if !output.status.success() {
        return Err("sing-box 管理接口未确认操作".into());
    }
    serde_json::from_slice(&output.stdout).map_err(|_| "sing-box 管理接口响应无效".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{ArgoWsInbound, test_defaults};

    #[test]
    fn revocations_journal_roundtrips_and_tracks_pending() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        Revocations::initialize(root).unwrap();
        // Idempotent second initialize does not overwrite existing entries.
        let mut journal = Revocations::load(root).unwrap();
        assert!(!journal.has_pending());
        journal
            .credentials
            .insert("11111111111111111111111111111111".into(), Status::Pending);
        journal.save(root).unwrap();

        Revocations::initialize(root).unwrap();
        let reloaded = Revocations::load(root).unwrap();
        assert_eq!(
            reloaded.status("11111111111111111111111111111111"),
            Some(Status::Pending)
        );
        assert!(reloaded.has_pending());
    }

    #[test]
    fn supported_only_allows_disabled_argo_or_xray_vless_ws() {
        let mut cfg = test_defaults();
        cfg.argo.enabled = false;
        assert!(supported(&cfg));

        cfg.argo.enabled = true;
        cfg.argo.ws_inbounds = vec![ArgoWsInbound {
            id: "ws-vless".into(),
            name: "Argo VLESS".into(),
            engine: EngineKind::Xray,
            protocol: WsProtocol::Vless,
            listen: "127.0.0.1".into(),
            port: 18081,
            tls: false,
        }];
        assert!(supported(&cfg));

        cfg.argo.ws_inbounds[0].protocol = WsProtocol::Vmess;
        assert!(!supported(&cfg));

        cfg.argo.ws_inbounds[0].protocol = WsProtocol::Vless;
        cfg.argo.ws_inbounds[0].engine = EngineKind::SingBox;
        assert!(!supported(&cfg));
    }

    #[test]
    fn drain_continues_after_first_failure_and_keeps_credentials_out_of_error() {
        let cfg = test_defaults();
        let credentials = SubscriptionNodeCredentials::generate(&cfg).unwrap();
        for failure in ["vless-reality-pqc", "anytls-tcp"] {
            let mut attempted = Vec::new();
            let error = drain_with(&cfg, &credentials, |tag, _| {
                attempted.push(tag.to_owned());
                if tag == failure {
                    Err(credentials.anytls_password.clone())
                } else {
                    Ok(())
                }
            })
            .unwrap_err();
            assert_eq!(
                attempted,
                [
                    "vless-reality-pqc",
                    "vless-xhttp-pqc",
                    "anytls-tcp",
                    "hysteria2-hop",
                    "tuic-bbr"
                ]
            );
            assert!(error.contains("4 个入站已确认"));
            assert!(error.contains(failure));
            assert!(!error.contains(&credentials.anytls_password));
        }
        drain_with(&cfg, &credentials, |_, _| Ok(())).unwrap();
    }

    #[test]
    fn missing_argo_identity_is_recorded_while_other_targets_continue() {
        let mut cfg = test_defaults();
        cfg.argo.enabled = true;
        let mut credentials = SubscriptionNodeCredentials::generate(&cfg).unwrap();
        let missing = &cfg.argo.ws_inbounds[0].id;
        credentials.argo_uuids.remove(missing);
        let mut attempted = Vec::new();
        let error = drain_with(&cfg, &credentials, |tag, _| {
            attempted.push(tag.to_owned());
            Ok(())
        })
        .unwrap_err();
        assert!(error.contains(&format!("argo-{missing}")));
        assert!(attempted.iter().any(|tag| tag == "tuic-bbr"));
    }

    #[test]
    fn prepare_filters_revoked_users_and_removes_stale_socket() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        Revocations::initialize(root).unwrap();
        let mut journal = Revocations::load(root).unwrap();
        journal
            .credentials
            .insert("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".into(), Status::Pending);
        journal
            .credentials
            .insert("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".into(), Status::Complete);
        journal.save(root).unwrap();

        let xray_cfg = root.join(store::XRAY_CONFIG_REL);
        let sb_cfg = root.join(store::SINGBOX_CONFIG_REL);
        std::fs::create_dir_all(xray_cfg.parent().unwrap()).unwrap();
        std::fs::create_dir_all(sb_cfg.parent().unwrap()).unwrap();
        std::fs::write(
            &xray_cfg,
            json!({
                "inbounds": [{
                    "tag": "vless-reality-pqc",
                    "settings": {
                        "clients": [
                            {"id": "1", "email": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
                            {"id": "2", "email": "cccccccccccccccccccccccccccccccc"}
                        ]
                    }
                }]
            })
            .to_string(),
        )
        .unwrap();
        std::fs::write(
            &sb_cfg,
            json!({
                "inbounds": [{
                    "tag": "anytls-tcp",
                    "users": [
                        {"name": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "password": "p1"},
                        {"name": "cccccccccccccccccccccccccccccccc", "password": "p2"}
                    ]
                }]
            })
            .to_string(),
        )
        .unwrap();

        // A directory at socket path must be rejected rather than deleted.
        let bad_sock = Core::Xray.socket(root);
        std::fs::create_dir_all(&bad_sock).unwrap();
        assert!(Core::Xray.prepare(root).is_err());
        std::fs::remove_dir(&bad_sock).unwrap();

        // On non-unix test hosts a dummy file cannot represent a Unix socket; on Unix test a real Unix socket.
        #[cfg(unix)]
        {
            std::fs::create_dir_all(bad_sock.parent().unwrap()).unwrap();
            let _listener = std::os::unix::net::UnixListener::bind(&bad_sock).unwrap();
            assert!(bad_sock.exists());
            Core::Xray.prepare(root).unwrap();
            assert!(!bad_sock.exists());
        }
        #[cfg(not(unix))]
        Core::Xray.prepare(root).unwrap();

        Core::SingBox.prepare(root).unwrap();

        let xray_out: Value = serde_json::from_slice(
            &std::fs::read(root.join("run/vsm-xray-credential/config.json")).unwrap(),
        )
        .unwrap();
        let clients = xray_out["inbounds"][0]["settings"]["clients"]
            .as_array()
            .unwrap();
        assert_eq!(clients.len(), 1);
        assert_eq!(clients[0]["email"], "cccccccccccccccccccccccccccccccc");

        let sb_out: Value = serde_json::from_slice(
            &std::fs::read(root.join("run/vsm-sing-box-credential/config.json")).unwrap(),
        )
        .unwrap();
        let users = sb_out["inbounds"][0]["users"].as_array().unwrap();
        assert_eq!(users.len(), 1);
        assert_eq!(users[0]["name"], "cccccccccccccccccccccccccccccccc");
    }

    #[test]
    fn configure_xray_injects_private_unix_handler_api() {
        let root = Path::new("/sandbox");
        let doc = configure_xray(root, r#"{"inbounds":[],"outbounds":[]}"#).unwrap();
        let parsed: Value = serde_json::from_str(&doc).unwrap();
        assert_eq!(parsed["api"]["tag"], "vsm-credential-api");
        assert_eq!(
            parsed["api"]["listen"],
            Core::Xray.socket(root).to_string_lossy().as_ref()
        );
        assert_eq!(parsed["api"]["services"], json!(["HandlerService"]));
    }

    #[test]
    fn revoke_records_pending_when_core_unreachable_and_is_idempotent_when_complete() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut cfg = test_defaults();
        cfg.domain = "sub.example.com".into();
        cfg.public_ip = "203.0.113.10".into();
        cfg.save(root).unwrap();
        crate::test_secrets::fixture(&cfg).save(root).unwrap();
        crate::apply::apply_all(root).unwrap();

        // Non-isolated mode rejects revocation drain.
        assert!(revoke(root, "default").is_err());

        // Prepare isolated state with one subscription credential and an applied config.
        let mut sec = Secrets::load_or_default(root).unwrap();
        let creds = SubscriptionNodeCredentials::generate(&cfg).unwrap();
        let cred_id = creds.id.clone();
        sec.isolated_subscriptions = true;
        sec.tokens[0].node_credentials = Some(creds);
        sec.save(root).unwrap();
        Revocations::initialize(root).unwrap();

        // Missing token returns error without mutating journal.
        assert!(revoke(root, "missing").is_err());
        assert_eq!(Revocations::load(root).unwrap().status(&cred_id), None);

        // Unreachable core leaves Pending status for retry.
        let err = revoke(root, "default").unwrap_err();
        assert!(err.contains("请重试同名吊销"));
        assert!(err.contains("个入站已确认"));
        assert_eq!(
            Revocations::load(root).unwrap().status(&cred_id),
            Some(Status::Pending)
        );

        // Complete status makes repeated revoke return Ok(()) immediately.
        let mut journal = Revocations::load(root).unwrap();
        journal.credentials.insert(cred_id, Status::Complete);
        journal.save(root).unwrap();
        revoke(root, "default").unwrap();
    }
}
