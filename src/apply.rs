//! Transactional configuration validation, generation publication, systemd unit
//! reconciliation, readiness verification, differential updates, and automatic rollback.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use sha2::{Digest, Sha256};

use crate::config::{CONFIG_REL, Config, VAR_DIR};
use crate::host_state;
use crate::render::{self, ClientBundle, CompiledDeployment};
use crate::revocation::{self, Core, Revocations};
use crate::secrets::{
    Secrets, SubscriptionNodeCredentials, SubscriptionToken, random_hex, random_urlsafe,
};
use crate::store::{
    self, APPLIED_CONFIG_REL, CURRENT_REL, GenerationMeta, SERVE_AUTH_REL, SINGBOX_CONFIG_REL,
    ServeAuth, XRAY_CONFIG_REL,
};

const UNIT_VSM: &str = include_str!("../templates/systemd/vps-sub-meter.service");
const UNIT_XRAY: &str = include_str!("../templates/systemd/vps-sub-meter-xray.service");
const UNIT_SINGBOX: &str = include_str!("../templates/systemd/vps-sub-meter-singbox.service");
const UNIT_CERT_RENEW_SERVICE: &str =
    include_str!("../templates/systemd/vps-sub-meter-cert-renew.service");
const UNIT_CERT_RENEW_TIMER: &str =
    include_str!("../templates/systemd/vps-sub-meter-cert-renew.timer");
const UNIT_ARGO: &str = include_str!("../templates/systemd/vps-sub-meter-argo.service");

const UNIT_VSM_REL: &str = "etc/systemd/system/vps-sub-meter.service";
const UNIT_XRAY_REL: &str = "etc/systemd/system/vps-sub-meter-xray.service";
const UNIT_SINGBOX_REL: &str = "etc/systemd/system/vps-sub-meter-singbox.service";
const UNIT_CERT_RENEW_SVC_REL: &str = "etc/systemd/system/vps-sub-meter-cert-renew.service";
const UNIT_CERT_RENEW_TIMER_REL: &str = "etc/systemd/system/vps-sub-meter-cert-renew.timer";
pub(crate) const ARGO_SERVICE: &str = "vps-sub-meter-argo.service";
const UNIT_ARGO_REL: &str = "etc/systemd/system/vps-sub-meter-argo.service";
const ARGO_INGRESS_REL: &str = "etc/cloudflared/vps-sub-meter-argo.yml";
const ARGO_TOKEN_REL: &str = "etc/cloudflared/vps-sub-meter-argo.token";
const MANAGED_UNITS: [&str; 5] = [
    "vps-sub-meter.service",
    "vps-sub-meter-xray.service",
    "vps-sub-meter-singbox.service",
    "vps-sub-meter-cert-renew.timer",
    ARGO_SERVICE,
];

#[derive(Debug, thiserror::Error)]
pub enum ApplyError {
    #[error("配置错误: {0}")]
    Config(#[from] crate::config::ConfigError),
    #[error("密钥错误: {0}")]
    Secrets(#[from] crate::secrets::SecretsError),
    #[error("编译错误: {0}")]
    Compile(#[from] render::CompileError),
    #[error("文件系统错误: {0}")]
    Io(#[from] std::io::Error),
    #[error("{0} 内核配置校验失败（现网服务未受影响）: {1}")]
    KernelCheck(&'static str, String),
    #[error("执行系统操作失败: {0}")]
    System(String),
    #[error("主配置在编辑期间已修改，请重新生成预览后重试")]
    StaleConfig,
}

#[derive(Clone, Debug, serde::Serialize)]
pub struct ApplyReport {
    pub generation_id: String,
    pub generation_changed: bool,
    pub direct_nodes: usize,
    pub singbox_nodes: usize,
    pub xray_restarted: bool,
    pub singbox_restarted: bool,
    pub serve_restarted: bool,
    pub hy2_rules_updated: bool,
    pub argo_warning: Option<String>,
    pub firewall_warning: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FailureStage {
    BeforeServiceSwitch,
    AfterServiceSwitch,
    DuringGenerationPublish,
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Hy2RuleSpec {
    pub interface: String,
    pub range: String,
    pub target_port: u16,
}

pub use crate::host_ops::{HostOps, LiveHostOps};

pub fn check_kernel_config(binary: &Path, is_xray: bool, json_doc: &str) -> Result<(), ApplyError> {
    check_kernel_config_with_asset(binary, is_xray, json_doc, None)
}

pub fn check_kernel_config_with_asset(
    binary: &Path,
    is_xray: bool,
    json_doc: &str,
    xray_asset_dir: Option<&Path>,
) -> Result<(), ApplyError> {
    let mut tmp = tempfile::Builder::new().suffix(".json").tempfile()?;
    std::io::Write::write_all(&mut tmp, json_doc.as_bytes())?;
    std::io::Write::flush(&mut tmp)?;
    let args: &[&str] = if is_xray {
        &["run", "-test", "-c"]
    } else {
        &["check", "-c"]
    };
    let mut cmd = Command::new(binary);
    cmd.args(args).arg(tmp.path());
    if is_xray {
        let asset = xray_asset_dir
            .map(PathBuf::from)
            .unwrap_or_else(|| host_state::resolve_xray_asset_dir(Path::new("/")));
        cmd.env("XRAY_LOCATION_ASSET", asset);
    }
    let out = cmd.output()?;
    if out.status.success() {
        Ok(())
    } else {
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let detail = stderr
            .lines()
            .chain(stdout.lines())
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .take(4)
            .collect::<Vec<_>>()
            .join(" | ");
        Err(ApplyError::KernelCheck(
            if is_xray { "xray" } else { "sing-box" },
            if detail.is_empty() {
                format!("exit={}", out.status)
            } else {
                detail
            },
        ))
    }
}

fn file_sha256_opt(path: &Path) -> Option<String> {
    let bytes = store::read_no_follow(path).ok()?;
    Some(format!("{:x}", Sha256::digest(bytes)))
}

/// Canonical SHA-256 fingerprint of all deployment-affecting configuration
/// (everything except live-reloaded `traffic` schedule/quota settings, plus the
/// resolved Argo preferred IP list when Argo is enabled, external custom client
/// templates, and the IP-mode leaf TLS certificate when present).
pub fn deployment_fingerprint(root: &Path, config: &Config) -> String {
    let preferred = config
        .argo
        .enabled
        .then(|| render::client::load_argo_preferred_entries(root, config));
    let templates = render::client::ClientTemplates::load(root);
    fingerprint_with_argo_entries(root, config, preferred.as_deref(), &templates)
}

fn fingerprint_with_argo_entries(
    root: &Path,
    config: &Config,
    preferred: Option<&[render::client::ArgoPreferredEntry]>,
    templates: &render::client::ClientTemplates,
) -> String {
    #[derive(serde::Serialize)]
    struct FingerprintInput<'a> {
        profile_name: &'a str,
        domain: &'a str,
        public_ip: &'a str,
        interface: &'a str,
        ipv4_only: bool,
        latency_probe_url: &'a str,
        server: &'a crate::config::ServerConfig,
        nodes: &'a crate::config::NodesConfig,
        argo: &'a crate::config::ArgoConfig,
        argo_preferred_ips: Option<&'a [render::client::ArgoPreferredEntry]>,
        mihomo_template_sha256: Option<String>,
        singbox_template_sha256: Option<String>,
        ip_mode_cert_sha256: Option<String>,
    }
    let ip_mode_cert_sha256 = config
        .is_ip_mode()
        .then(|| {
            file_sha256_opt(
                &root
                    .join(VAR_DIR)
                    .join("certificates")
                    .join(config.tls_sni())
                    .join("fullchain.pem"),
            )
        })
        .flatten();
    let (mihomo_template_sha256, singbox_template_sha256) = templates.fingerprints();
    let input = FingerprintInput {
        profile_name: &config.profile_name,
        domain: &config.domain,
        public_ip: &config.public_ip,
        interface: &config.interface,
        ipv4_only: config.ipv4_only,
        latency_probe_url: &config.latency_probe_url,
        server: &config.server,
        nodes: &config.nodes,
        argo: &config.argo,
        argo_preferred_ips: preferred,
        mihomo_template_sha256,
        singbox_template_sha256,
        ip_mode_cert_sha256,
    };
    let bytes = serde_json::to_vec(&input).expect("deployment fingerprint serializes");
    format!("{:x}", Sha256::digest(bytes))
}

/// Returns true when the current `config` has deployment changes that have not
/// yet been compiled and published into `generation`.
pub fn has_pending_changes(
    root: &Path,
    config: &Config,
    generation: Option<&GenerationMeta>,
) -> bool {
    let Some(meta) = generation else {
        return true;
    };
    if let Some(published) = meta.config_fingerprint.as_deref() {
        return published != deployment_fingerprint(root, config);
    }
    let expected_direct: Vec<&str> = [
        (
            config.nodes.vless_reality_pqc.enabled,
            config.nodes.vless_reality_pqc.name.as_str(),
        ),
        (
            config.nodes.vless_xhttp_pqc.enabled,
            config.nodes.vless_xhttp_pqc.name.as_str(),
        ),
        (
            config.nodes.anytls_tcp.enabled,
            config.nodes.anytls_tcp.name.as_str(),
        ),
        (
            config.nodes.hysteria2_hop.enabled,
            config.nodes.hysteria2_hop.name.as_str(),
        ),
        (
            config.nodes.tuic_bbr.enabled,
            config.nodes.tuic_bbr.name.as_str(),
        ),
    ]
    .into_iter()
    .filter_map(|(enabled, name)| enabled.then_some(name))
    .collect();
    let published_direct: Vec<&str> = meta.direct_nodes.iter().map(String::as_str).collect();
    expected_direct != published_direct || config.argo.enabled != !meta.argo_files.is_empty()
}

pub fn apply_all(root: &Path) -> Result<ApplyReport, ApplyError> {
    apply_inputs(root, None, None, None, None)
}

pub enum SubscriptionEdit {
    Enable,
    Disable,
    Add(String),
    RotateLink,
    RevokeShared(String),
}

type ScopedBundles = BTreeMap<String, (ClientBundle, Option<ClientBundle>)>;

pub fn unique_token_index(tokens: &[SubscriptionToken], name: &str) -> Result<usize, ApplyError> {
    let mut matches = tokens
        .iter()
        .enumerate()
        .filter(|(_, token)| token.name == name);
    let (index, _) = matches
        .next()
        .ok_or_else(|| ApplyError::System("未找到该名称的凭据".into()))?;
    if matches.next().is_some() {
        return Err(ApplyError::System("该名称对应多个凭据，操作已取消".into()));
    }
    Ok(index)
}

/// Remove a shared-mode token, enforcing unique-name matching and keeping at
/// least one subscription. Shared by the legacy CLI revoke path and the forced
/// shared revocation deployment so both apply identical rules.
pub fn remove_shared_token(
    tokens: &mut Vec<SubscriptionToken>,
    name: &str,
) -> Result<SubscriptionToken, ApplyError> {
    let index = unique_token_index(tokens, name)?;
    if tokens.len() == 1 {
        return Err(ApplyError::System(
            "不能吊销最后一个凭据，请使用轮换功能".into(),
        ));
    }
    Ok(tokens.remove(index))
}

fn deployment_core_binary(root: &Path, core: Core, isolated: bool) -> Option<PathBuf> {
    if isolated {
        let binary = core.binary(root);
        binary.is_file().then_some(binary)
    } else {
        host_state::resolve_core_binary(root, core.name())
    }
}

fn edit_scoped_tokens(
    secrets: &mut Secrets,
    config: &Config,
    revocations: &Revocations,
    edit: Option<SubscriptionEdit>,
) -> Result<(), ApplyError> {
    match edit {
        Some(SubscriptionEdit::Add(name)) => {
            let name = name.trim();
            if name.is_empty()
                || name.chars().any(char::is_control)
                || secrets.tokens.iter().any(|token| token.name == name)
            {
                return Err(ApplyError::System("凭据名称无效或已存在".into()));
            }
            secrets.tokens.push(SubscriptionToken {
                name: name.to_owned(),
                token: random_urlsafe(32)?,
                created_at: chrono::Utc::now().timestamp(),
                node_credentials: Some(SubscriptionNodeCredentials::generate(config)?),
            });
        }
        Some(SubscriptionEdit::RotateLink) => {
            let default = secrets
                .tokens
                .iter_mut()
                .find(|token| {
                    token
                        .node_credentials
                        .as_ref()
                        .is_some_and(|credentials| revocations.status(&credentials.id).is_none())
                })
                .ok_or_else(|| ApplyError::System("当前没有有效的订阅凭据".into()))?;
            default.token = random_urlsafe(32)?;
            default.created_at = chrono::Utc::now().timestamp();
        }
        Some(SubscriptionEdit::Enable | SubscriptionEdit::Disable) | None => {}
        Some(SubscriptionEdit::RevokeShared(_)) => {}
    }
    for token in &mut secrets.tokens {
        match &mut token.node_credentials {
            Some(credentials) if revocations.status(&credentials.id).is_none() => {
                credentials.ensure_argo_identities(config)?
            }
            Some(_) => {}
            None => token.node_credentials = Some(SubscriptionNodeCredentials::generate(config)?),
        }
    }
    let mut ids = std::collections::BTreeSet::new();
    for credentials in secrets
        .tokens
        .iter()
        .filter_map(|token| token.node_credentials.as_ref())
    {
        if !store::is_subscription_id(&credentials.id) || !ids.insert(credentials.id.as_str()) {
            return Err(ApplyError::System("独立节点凭据标识无效或重复".into()));
        }
    }
    Ok(())
}

pub fn edit_subscriptions(root: &Path, edit: SubscriptionEdit) -> Result<(), ApplyError> {
    apply_with_keys(
        root,
        DeploymentInput {
            subscription_edit: Some(edit),
            ..DeploymentInput::default()
        },
        &LiveHostOps,
        None,
    )?;
    Ok(())
}

pub fn rotate_node_keys(root: &Path) -> Result<ApplyReport, ApplyError> {
    apply_with_keys(
        root,
        DeploymentInput {
            rotate_keys: true,
            ..DeploymentInput::default()
        },
        &LiveHostOps,
        None,
    )
}

pub fn apply_candidate(root: &Path, config: Config) -> Result<ApplyReport, ApplyError> {
    apply_candidate_at_revision(root, config, None)
}

pub fn apply_candidate_at_revision(
    root: &Path,
    config: Config,
    revision: Option<&str>,
) -> Result<ApplyReport, ApplyError> {
    apply_inputs(root, Some(config), revision, None, None)
}

pub fn apply_candidate_with_argo_ips(
    root: &Path,
    config: Config,
    revision: &str,
    contents: &str,
) -> Result<ApplyReport, ApplyError> {
    apply_inputs(root, Some(config), Some(revision), Some(contents), None)
}

pub fn apply_inputs(
    root: &Path,
    candidate: Option<Config>,
    revision: Option<&str>,
    argo_ips: Option<&str>,
    argo_token: Option<&str>,
) -> Result<ApplyReport, ApplyError> {
    apply_with_keys(
        root,
        DeploymentInput {
            candidate,
            revision,
            argo_ips,
            argo_token,
            ..DeploymentInput::default()
        },
        &LiveHostOps,
        None,
    )
}

#[derive(Default)]
struct DeploymentInput<'a> {
    rotate_keys: bool,
    subscription_edit: Option<SubscriptionEdit>,
    candidate: Option<Config>,
    revision: Option<&'a str>,
    argo_ips: Option<&'a str>,
    argo_token: Option<&'a str>,
}

pub fn apply_with_ops(
    root: &Path,
    candidate: Option<Config>,
    revision: Option<&str>,
    ops: &dyn HostOps,
    inject_failure: Option<FailureStage>,
) -> Result<ApplyReport, ApplyError> {
    apply_with_keys(
        root,
        DeploymentInput {
            candidate,
            revision,
            ..DeploymentInput::default()
        },
        ops,
        inject_failure,
    )
}

#[derive(serde::Serialize)]
struct UnitSnapshot {
    unit: &'static str,
    was_active: bool,
    was_enabled: bool,
    switched: bool,
}

#[derive(serde::Deserialize)]
struct StoredUnitSnapshot {
    unit: String,
    was_active: bool,
    was_enabled: bool,
    switched: bool,
}

impl TryFrom<StoredUnitSnapshot> for UnitSnapshot {
    type Error = &'static str;

    fn try_from(snapshot: StoredUnitSnapshot) -> Result<Self, Self::Error> {
        let unit = MANAGED_UNITS
            .into_iter()
            .find(|unit| *unit == snapshot.unit)
            .ok_or("未知的部署事务服务")?;
        Ok(Self {
            unit,
            was_active: snapshot.was_active,
            was_enabled: snapshot.was_enabled,
            switched: snapshot.switched,
        })
    }
}

impl<'de> serde::Deserialize<'de> for UnitSnapshot {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        StoredUnitSnapshot::deserialize(deserializer)?
            .try_into()
            .map_err(serde::de::Error::custom)
    }
}

#[derive(serde::Serialize, serde::Deserialize)]
struct DeploymentJournal {
    files: Vec<FileBackup>,
    units: Option<[UnitSnapshot; 5]>,
    hy2: Option<Hy2RuleSpec>,
    #[serde(default)]
    nft_table: Option<String>,
    ufw: Option<Vec<String>>,
}

fn remove_journal(path: &Path) -> std::io::Result<()> {
    fs::remove_file(path)?;
    store::sync_parent(path)
}

pub fn recover(root: &Path) -> Result<bool, ApplyError> {
    let _lock = store::lock_deployment(&root.join(VAR_DIR))?;
    if root == Path::new("/") {
        fix_runtime_permissions()?;
    }
    recover_interrupted(root, &LiveHostOps)
}

fn recover_interrupted(root: &Path, ops: &dyn HostOps) -> Result<bool, ApplyError> {
    let path = root.join(store::DEPLOYMENT_JOURNAL_REL);
    let bytes = match store::read_no_follow(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error.into()),
    };
    let mut journal: DeploymentJournal = serde_json::from_slice(&bytes)
        .map_err(|error| ApplyError::System(format!("无法读取部署恢复记录: {error}")))?;
    if journal.files.iter().any(|file| {
        !file.path.starts_with(root)
            || file
                .path
                .components()
                .any(|component| matches!(component, std::path::Component::ParentDir))
    }) || (journal.units.is_some()
        && !((ops.is_live() && root == Path::new("/")) || ops.manage_in_sandbox()))
    {
        return Err(ApplyError::System(
            "部署恢复记录与当前部署根目录不匹配".into(),
        ));
    }
    for unit in journal.units.iter_mut().flatten() {
        unit.switched = true;
    }
    restore_deployment(root, ops, &journal, journal.ufw.as_deref()).map_err(ApplyError::System)?;
    remove_journal(&path)?;
    Ok(true)
}

struct ArgoDeployment {
    binary: PathBuf,
    ingress: Vec<u8>,
    unit: String,
    token: Vec<u8>,
    unit_changed: bool,
    changed: bool,
}

fn stage_argo(
    config: &Config,
    secrets: &Secrets,
    certs: &render::CertPaths,
    new_token: Option<&str>,
    backups: &[FileBackup; 3],
    ops: &dyn HostOps,
) -> Result<Option<ArgoDeployment>, ApplyError> {
    if !config.argo.enabled {
        if new_token.is_some() {
            return Err(ApplyError::System("配置 Tunnel Token 前须启用 Argo".into()));
        }
        return Ok(None);
    }
    let token = match new_token {
        Some(token) => {
            let token = token.trim();
            if token.is_empty() || token.len() > 4096 || token.chars().any(char::is_whitespace) {
                return Err(ApplyError::System("Tunnel Token 格式无效".into()));
            }
            format!("{token}\n").into_bytes()
        }
        None => match backups[0].bytes.as_ref() {
            Some(token) if token.iter().any(|byte| !byte.is_ascii_whitespace()) => token.clone(),
            _ if backups[2].bytes.is_some() => {
                return Err(ApplyError::System("托管 Argo 单元缺少 Tunnel Token".into()));
            }
            _ => return Ok(None),
        },
    };
    let ingress = render::compile_argo_ingress(config, secrets, certs)?;
    let bin = ops.prepare_argo(&ingress)?;
    let unit = UNIT_ARGO.replace("{{CLOUDFLARED_BIN}}", &bin);
    let unit_changed = backups[2].bytes.as_deref() != Some(unit.as_bytes());
    let changed = unit_changed
        || backups[1].bytes.as_deref() != Some(&ingress)
        || backups[0].bytes.as_deref() != Some(&token);
    Ok(Some(ArgoDeployment {
        binary: PathBuf::from(bin),
        ingress,
        unit,
        token,
        unit_changed,
        changed,
    }))
}

impl UnitSnapshot {
    fn switch(&mut self, ops: &dyn HostOps, command: &[&str]) -> Result<(), ApplyError> {
        // A command can alter the running process before reporting an error.
        self.switched = true;
        let mut args = command.to_vec();
        args.push(self.unit);
        ops.systemctl(&args)
    }
}

fn hy2_rule_spec(config: &Config) -> Option<Hy2RuleSpec> {
    if !config.nodes.hysteria2_hop.enabled {
        return None;
    }
    let (start, end) = config.parse_hop_range().ok().flatten()?;
    Some(Hy2RuleSpec {
        interface: config.interface.clone(),
        range: format!("{start}-{end}"),
        target_port: config.nodes.hysteria2_hop.port,
    })
}

fn strip_hy2_hooks(unit_text: &str) -> String {
    unit_text
        .lines()
        .filter(|line| !line.contains("net.sh apply-hy2") && !line.contains("net.sh cleanup-hy2"))
        .collect::<Vec<_>>()
        .join("\n")
}

fn render_xray_unit(root: &Path, isolated: bool) -> String {
    let (xray_bin, config_path, credential_hooks) = core_unit_settings(root, Core::Xray, isolated);
    let asset_dir = host_state::resolve_xray_asset_unit_path(root);
    UNIT_XRAY
        .replace("{{XRAY_BIN}}", &xray_bin)
        .replace("{{XRAY_ASSET_DIR}}", &asset_dir)
        .replace("{{CORE_CONFIG}}", &config_path)
        .replace("{{CREDENTIAL_HOOKS}}", &credential_hooks)
}

fn render_singbox_unit(root: &Path, config: &Config, isolated: bool) -> String {
    let (sb_bin, config_path, credential_hooks) = core_unit_settings(root, Core::SingBox, isolated);
    let hop_hooks = if config.nodes.hysteria2_hop.enabled
        && let Ok(Some((start, end))) = config.parse_hop_range()
    {
        format!(
            "ExecStartPre=+/usr/local/lib/vps-sub-meter/net.sh apply-hy2 {} {}-{} {}\n\
             ExecStopPost=+/usr/local/lib/vps-sub-meter/net.sh cleanup-hy2\n",
            config.interface, start, end, config.nodes.hysteria2_hop.port
        )
    } else {
        "ExecStartPre=+/usr/local/lib/vps-sub-meter/net.sh cleanup-hy2\n".to_owned()
    };
    UNIT_SINGBOX
        .replace("{{HY2_HOOKS}}", &hop_hooks)
        .replace("{{SINGBOX_BIN}}", &sb_bin)
        .replace("{{CORE_CONFIG}}", &config_path)
        .replace("{{CREDENTIAL_HOOKS}}", &credential_hooks)
}

fn core_unit_settings(root: &Path, core: Core, isolated: bool) -> (String, String, String) {
    if !isolated {
        return (
            host_state::resolve_core_unit_exec_path(root, core.name()),
            format!("/etc/vps-sub-meter/{}/config.json", core.name()),
            String::new(),
        );
    }
    let dir = core.runtime_name();
    let mut hooks = format!(
        "RuntimeDirectory={dir}\nRuntimeDirectoryMode=0700\nExecStartPre=/usr/local/bin/vps-sub-meter token prepare-core {}\n",
        core.name()
    );
    if matches!(core, Core::SingBox) {
        hooks.push_str(&format!(
            "Environment=VSM_CREDENTIAL_SOCKET=/run/{dir}/control.sock\n"
        ));
    }
    (
        format!("/{}/{}", revocation::CORE_DIR, core.name()),
        format!("/run/{dir}/config.json"),
        hooks,
    )
}

pub(crate) fn serve_listener_or_tls_changed(old: Option<&Config>, new: &Config) -> bool {
    let Some(old) = old else {
        return true;
    };
    let listeners = |config: &Config| {
        config.enabled_listeners().ok().map(|listeners| {
            listeners
                .into_iter()
                .filter(|listener| listener.owner == "vsm-serve")
                .collect::<Vec<_>>()
        })
    };
    listeners(old) != listeners(new)
        || old.effective_cert_mode() != new.effective_cert_mode()
        || old.tls_sni() != new.tls_sni()
        || old.xray_fronts_443() != new.xray_fronts_443()
}

fn core_uses_certificate(config: &Config, unit: &str) -> bool {
    use crate::config::EngineKind;
    let (engine, direct_tls) = match unit {
        "vps-sub-meter-xray.service" => (EngineKind::Xray, config.nodes.vless_xhttp_pqc.enabled),
        "vps-sub-meter-singbox.service" => (
            EngineKind::SingBox,
            config.nodes.anytls_tcp.enabled
                || config.nodes.hysteria2_hop.enabled
                || config.nodes.tuic_bbr.enabled,
        ),
        _ => return false,
    };
    direct_tls
        || (config.argo.enabled
            && config
                .argo
                .ws_inbounds
                .iter()
                .any(|ws| ws.engine == engine && ws.tls))
}

pub fn refresh_external_certificate(
    root: &Path,
    domain: &str,
    sources: Option<(&str, &str)>,
) -> Result<ApplyReport, ApplyError> {
    let revision = store::config_revision(root)?;
    let mut config = Config::load(root)?;
    if !config.is_external_cert() || !config.tls_sni().eq_ignore_ascii_case(domain) {
        return Err(ApplyError::System("目标域名未启用外部证书模式".into()));
    }
    if let Some((cert, key)) = sources {
        config.server.external_cert_path = Some(cert.to_owned());
        config.server.external_key_path = Some(key.to_owned());
    }
    apply_candidate_at_revision(root, config, Some(&revision))
}

fn apply_with_keys(
    root: &Path,
    input: DeploymentInput<'_>,
    ops: &dyn HostOps,
    inject_failure: Option<FailureStage>,
) -> Result<ApplyReport, ApplyError> {
    let DeploymentInput {
        rotate_keys,
        subscription_edit,
        candidate,
        revision,
        argo_ips,
        argo_token,
    } = input;
    let _lock = store::lock_deployment(&root.join(VAR_DIR))?;
    let live = ops.is_live() && root == Path::new("/");
    if live {
        fix_runtime_permissions()?;
    }
    recover_interrupted(root, ops)?;
    if let Some(revision) = revision
        && store::config_revision(root)? != revision
    {
        return Err(ApplyError::StaleConfig);
    }

    let old_config = store::applied_config(root)?;
    let (config, previous_config) = match candidate {
        Some(config) => (config, Some(backup(root, CONFIG_REL, 0o640)?)),
        None if subscription_edit.is_some() => (
            old_config
                .clone()
                .ok_or_else(|| ApplyError::System("请先应用节点配置".into()))?,
            None,
        ),
        None => (Config::load(root)?, None),
    };
    config.validate()?;
    if argo_ips.is_some()
        && (revision.is_none()
            || config.argo.preferred_ips.is_some()
            || config.argo.preferred_ips_file.trim().is_empty())
    {
        return Err(ApplyError::System(
            "Argo 优选 IP 更新需要当前配置 revision 和文件模式".into(),
        ));
    }

    let previous = Secrets::load_or_default(root)?;
    let mut secrets = if rotate_keys {
        Secrets {
            tokens: previous.tokens.clone(),
            isolated_subscriptions: previous.isolated_subscriptions,
            ..Secrets::default()
        }
    } else {
        previous.clone()
    };
    let revoke_shared_name = match &subscription_edit {
        Some(SubscriptionEdit::RevokeShared(name)) => Some(name.clone()),
        _ => None,
    };
    if let Some(name) = &revoke_shared_name {
        if previous.isolated_subscriptions {
            return Err(ApplyError::System("独立节点凭据模式不支持共享吊销".into()));
        }
        let auth = store::read_serve_auth(root)
            .map_err(|error| ApplyError::System(format!("serve-auth.json 不可用: {error}")))?;
        if auth.scoped_tokens.is_some() {
            return Err(ApplyError::System(
                "serve-auth.json 与共享节点凭据模式不一致，请重新应用配置".into(),
            ));
        }
        require_shared_subscription_credentials(root, &previous)?;
        let removed = remove_shared_token(&mut secrets.tokens, name)?;
        if !store::constant_time_hash_match(&auth.token_sha256, &removed.token)
            || secrets.tokens.iter().any(|t| t.token == removed.token)
        {
            return Err(ApplyError::System(
                "目标订阅凭据缺失或重复，请核对授权文件后重新应用配置".into(),
            ));
        }
        secrets.rotate_shared_node_credentials(&config)?;
    }
    let enable_isolation = matches!(&subscription_edit, Some(SubscriptionEdit::Enable));
    let disable_isolation = matches!(&subscription_edit, Some(SubscriptionEdit::Disable));
    if enable_isolation && !secrets.isolated_subscriptions {
        Revocations::initialize(root)?;
        secrets.isolated_subscriptions = true;
    } else if disable_isolation {
        if !secrets.isolated_subscriptions {
            return Err(ApplyError::System("当前未启用独立节点凭据".into()));
        }
        let state = Revocations::load(root)?;
        if state.has_pending() {
            return Err(ApplyError::System(
                "有待完成的订阅吊销，请先完成断连后再关闭独立节点凭据".into(),
            ));
        }
        secrets.tokens.retain(|token| {
            token
                .node_credentials
                .as_ref()
                .is_none_or(|credentials| state.status(&credentials.id).is_none())
        });
        for token in &mut secrets.tokens {
            token.node_credentials = None;
        }
        secrets.rotate_shared_node_credentials(&config)?;
        secrets.isolated_subscriptions = false;
    }
    let isolated = secrets.isolated_subscriptions;
    let revocations = if isolated {
        if !revocation::supported(&config) {
            return Err(ApplyError::System(
                "独立节点凭据仅支持 Xray VLESS 的 Argo 入站".into(),
            ));
        }
        let state = Revocations::load(root)?;
        if state.has_pending() {
            return Err(ApplyError::System(
                "有待完成的订阅吊销，请重试该操作后再应用配置".into(),
            ));
        }
        state
    } else {
        Revocations::default()
    };
    let xray_bin = deployment_core_binary(root, Core::Xray, isolated);
    let sb_bin = deployment_core_binary(root, Core::SingBox, isolated);
    if isolated
        && live
        && ((config.any_xray_enabled() && xray_bin.is_none())
            || (config.any_singbox_enabled() && sb_bin.is_none()))
    {
        return Err(ApplyError::System(
            "缺少对应的精确断连内核，请先安装受签名校验的可吊销内核包".into(),
        ));
    }
    if rotate_keys && isolated {
        for token in &mut secrets.tokens {
            if let Some(credentials) = &token.node_credentials
                && revocations.status(&credentials.id).is_none()
            {
                token.node_credentials = Some(SubscriptionNodeCredentials::generate(&config)?);
            }
        }
    }
    secrets.ensure_populated(&config, xray_bin.as_deref())?;
    if isolated {
        edit_scoped_tokens(&mut secrets, &config, &revocations, subscription_edit)?;
    } else if subscription_edit.is_some() && !disable_isolation && revoke_shared_name.is_none() {
        return Err(ApplyError::System("请先启用独立节点凭据".into()));
    }

    let preferred = config.argo.enabled.then(|| match argo_ips {
        Some(text) => render::client::parse_argo_preferred_entries(text),
        None => render::client::load_argo_preferred_entries(root, &config),
    });
    let templates = render::client::ClientTemplates::load(root);
    let fingerprint =
        fingerprint_with_argo_entries(root, &config, preferred.as_deref(), &templates);
    let mut compiled =
        render::compile_deployment(root, root, &config, &secrets, preferred.clone(), &templates)?;
    let scoped_identities: Option<Vec<_>> = isolated.then(|| {
        secrets
            .tokens
            .iter()
            .filter_map(|token| token.node_credentials.as_ref())
            .filter(|credentials| revocations.status(&credentials.id).is_none())
            .cloned()
            .collect()
    });
    let scoped = if let Some(identities) = &scoped_identities {
        let (xray, singbox) = render::compile_subscription_servers(
            &config,
            &secrets,
            &render::cert_paths(root, &config),
            identities,
        )?;
        compiled.xray_server = xray
            .map(|doc| revocation::configure_xray(root, &doc))
            .transpose()?;
        compiled.singbox_server = singbox;
        Some(
            identities
                .iter()
                .map(|credentials| {
                    Ok((
                        credentials.id.clone(),
                        render::compile_subscription_clients_with_templates(
                            root,
                            &config,
                            &secrets,
                            credentials,
                            preferred.as_deref(),
                            &templates,
                        )?,
                    ))
                })
                .collect::<Result<ScopedBundles, render::CompileError>>()?,
        )
    } else {
        None
    };

    let manage_services = live || ops.manage_in_sandbox();
    let live_certs = render::cert_paths(root, &config);
    let staged_cert = if manage_services && config.is_external_cert() {
        let dir = tempfile::tempdir()?;
        let paths = render::external_cert_paths(dir.path(), config.tls_sni());
        let (cert, key) = config
            .external_cert_sources()
            .unwrap_or((&live_certs.fullchain, &live_certs.privkey));
        ops.sync_external_cert(config.tls_sni(), cert, key, dir.path())?;
        if live {
            crate::serve::load_rustls_config(
                Path::new(&paths.fullchain),
                Path::new(&paths.privkey),
            )
            .map_err(|error| ApplyError::System(format!("订阅 TLS 无法加载外部证书: {error}")))?;
        }
        let (xray, singbox) = if let Some(identities) = &scoped_identities {
            let (xray, singbox) =
                render::compile_subscription_servers(&config, &secrets, &paths, identities)?;
            (
                xray.map(|doc| revocation::configure_xray(root, &doc))
                    .transpose()?,
                singbox,
            )
        } else {
            (
                render::server::compile_xray_server(&config, &secrets, &paths)?,
                render::server::compile_singbox_server(&config, &secrets, &paths)?,
            )
        };
        preflight_kernels(
            root,
            xray.as_deref(),
            singbox.as_deref(),
            xray_bin.as_deref(),
            sb_bin.as_deref(),
            isolated,
        )?;
        Some((dir, paths))
    } else {
        preflight_kernels(
            root,
            compiled.xray_server.as_deref(),
            compiled.singbox_server.as_deref(),
            xray_bin.as_deref(),
            sb_bin.as_deref(),
            isolated,
        )?;
        None
    };

    let mut backups = vec![
        backup(root, crate::secrets::SECRETS_REL, 0o600)?,
        backup(root, SERVE_AUTH_REL, 0o640)?,
        backup(root, CURRENT_REL, 0o640)?,
        backup(root, XRAY_CONFIG_REL, 0o640)?,
        backup(root, SINGBOX_CONFIG_REL, 0o640)?,
        backup(root, UNIT_VSM_REL, 0o644)?,
        backup(root, UNIT_XRAY_REL, 0o644)?,
        backup(root, UNIT_SINGBOX_REL, 0o644)?,
        backup(root, UNIT_CERT_RENEW_SVC_REL, 0o644)?,
        backup(root, UNIT_CERT_RENEW_TIMER_REL, 0o644)?,
        backup(root, APPLIED_CONFIG_REL, 0o640)?,
    ];
    let argo_backups = [
        backup(root, ARGO_TOKEN_REL, 0o600)?,
        backup(root, ARGO_INGRESS_REL, 0o600)?,
        backup(root, UNIT_ARGO_REL, 0o644)?,
    ];
    let argo = if manage_services {
        stage_argo(
            &config,
            &secrets,
            &live_certs,
            argo_token,
            &argo_backups,
            ops,
        )?
    } else {
        if argo_token.is_some() {
            return Err(ApplyError::System(
                "请在正式部署环境应用 Tunnel Token".into(),
            ));
        }
        None
    };
    backups.extend(argo_backups);
    if live {
        backups.push(backup(root, host_state::HOST_STATE_REL, 0o640)?);
    }
    if let Some(prev_cfg) = previous_config {
        backups.push(prev_cfg);
    }

    let argo_ips_path = if argo_ips.is_some() {
        let path = host_state::resolve_under_root(root, config.argo.preferred_ips_file.trim());
        if backups.iter().any(|file| file.path == path)
            || path
                .components()
                .any(|component| matches!(component, std::path::Component::ParentDir))
        {
            return Err(ApplyError::System(
                "Argo 优选 IP 文件路径无效或与部署文件冲突".into(),
            ));
        }
        let mode = match fs::symlink_metadata(&path) {
            Ok(meta) if meta.is_file() => {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    meta.permissions().mode() & 0o777
                }
                #[cfg(not(unix))]
                0o644
            }
            Ok(_) => {
                return Err(ApplyError::System(
                    "Argo 优选 IP 路径必须指向普通文件".into(),
                ));
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => 0o644,
            Err(error) => return Err(error.into()),
        };
        let previous = backup_path(path.clone(), mode)?;
        backups.push(previous);
        Some((path, mode))
    } else {
        None
    };

    let external_cert_changed = if let Some((_, staged)) = &staged_cert {
        let cert = backup_path(PathBuf::from(&live_certs.fullchain), 0o640)?;
        let key = backup_path(PathBuf::from(&live_certs.privkey), 0o640)?;
        let changed = Some(fs::read(&staged.fullchain)?) != cert.bytes
            || Some(fs::read(&staged.privkey)?) != key.bytes;
        backups.extend([cert, key]);
        changed
    } else {
        false
    };
    let unit_snapshots = manage_services.then(|| {
        MANAGED_UNITS.map(|unit| UnitSnapshot {
            unit,
            was_active: ops.is_active(unit),
            was_enabled: ops.is_enabled(unit),
            switched: false,
        })
    });
    let old_hy2 = old_config.as_ref().and_then(hy2_rule_spec);
    let new_hy2 = hy2_rule_spec(&config);
    let nft_table = if manage_services {
        ops.snapshot_hy2()?
    } else {
        None
    };
    let old_ufw = manage_services
        .then(|| host_state::HostState::load_or_default(root).map(|state| state.ufw_rules))
        .transpose()?;

    // Stage immutable client generation directory (current.json is NOT switched yet).
    let previous_generation = store::current_generation(root)?;
    let reuse_generation = previous_generation
        .as_ref()
        .is_some_and(|meta| match &scoped {
            Some(bundles) => scoped_generation_matches(root, meta, bundles, &compiled),
            None => generation_matches(root, meta, &compiled),
        });
    let gen_id = if reuse_generation {
        previous_generation.as_ref().unwrap().id.clone()
    } else {
        random_hex(12)?
    };
    let gen_dir = root.join(VAR_DIR).join("generations").join(&gen_id);
    let files = if reuse_generation || isolated {
        bundle_filenames(&compiled.clients)
    } else {
        write_client_bundle(&gen_dir, &compiled.clients)?
    };
    let (argo_nodes, argo_files) = match &compiled.argo_clients {
        Some(argo) => {
            let af = if reuse_generation || isolated {
                bundle_filenames(argo)
            } else {
                write_client_bundle(&gen_dir.join("argo"), argo)?
            };
            (argo.direct_node_names.clone(), af)
        }
        None => (Vec::new(), Vec::new()),
    };
    if let Some(bundles) = &scoped
        && !reuse_generation
    {
        let subscriptions = gen_dir.join("subscriptions");
        store::ensure_dir_mode(&gen_dir, 0o750)?;
        store::ensure_dir_mode(&subscriptions, 0o750)?;
        for (id, (direct, argo)) in bundles {
            let path = subscriptions.join(id);
            write_client_bundle(&path, direct)?;
            if let Some(argo) = argo {
                write_client_bundle(&path.join("argo"), argo)?;
            }
        }
    }

    let meta = GenerationMeta {
        id: gen_id.clone(),
        isolated_subscriptions: isolated,
        files,
        direct_nodes: compiled.clients.direct_node_names.clone(),
        singbox_nodes: compiled.clients.singbox_node_names.clone(),
        argo_nodes,
        argo_files,
        config_fingerprint: Some(fingerprint),
        subscription: Some(store::PublishedSubscription::from_config(&config)),
    };

    let mut journal = DeploymentJournal {
        files: backups,
        units: unit_snapshots,
        hy2: old_hy2,
        nft_table,
        ufw: old_ufw,
    };
    let journal_path = root.join(store::DEPLOYMENT_JOURNAL_REL);
    let serialized = serde_json::to_vec(&journal).map_err(std::io::Error::other)?;
    store::write_atomic(&journal_path, &serialized, 0o600)?;
    store::sync_parent(&journal_path)?;
    let mut firewall_touched = false;
    let result = (|| {
        if let (Some(contents), Some((path, mode))) = (argo_ips, argo_ips_path) {
            store::write_atomic_preserving_owner(&path, contents.as_bytes(), mode)?;
        }
        if let Some((_, staged)) = &staged_cert
            && external_cert_changed
        {
            let cert_base = root.join(VAR_DIR).join("certificates");
            ops.sync_external_cert(
                config.tls_sni(),
                &staged.fullchain,
                &staged.privkey,
                &cert_base,
            )?;
        }
        let result = execute_differential_commit(
            root,
            &config,
            old_config.as_ref(),
            &secrets,
            &previous,
            &compiled,
            &meta,
            &journal.files,
            journal.hy2.as_ref(),
            new_hy2.as_ref(),
            ops,
            journal.units.as_mut(),
            external_cert_changed,
            argo.as_ref(),
            inject_failure,
        )?;
        if revoke_shared_name.is_some() && manage_services {
            let (xray_switched, singbox_switched, ..) = result;
            if (compiled.xray_server.is_some() && !xray_switched)
                || (compiled.singbox_server.is_some() && !singbox_switched)
            {
                return Err(ApplyError::System("共享凭据轮换未完成内核切换".into()));
            }
        }
        if manage_services {
            firewall_touched = true;
            if let Some(error) = ops.sync_ufw(&collect_firewall_ports(&config)) {
                return Err(ApplyError::System(error));
            }
        }
        if inject_failure == Some(FailureStage::DuringGenerationPublish) {
            return Err(ApplyError::System("注入失败: 批次发布失败".into()));
        }
        if live {
            let mut state = host_state::HostState::load_or_default(root)?;
            let count = state.units_managed.len();
            for unit in MANAGED_UNITS
                .into_iter()
                .filter(|unit| *unit != ARGO_SERVICE || argo.is_some())
            {
                state.record_unit(unit);
            }
            state.record_unit("vps-sub-meter-cert-renew.service");
            if state.units_managed.len() != count {
                state.save(root)?;
            }
        }
        write_if_changed(
            &root.join(CURRENT_REL),
            &serde_json::to_vec_pretty(&meta).unwrap(),
            0o640,
        )?;
        if live {
            ops.fix_permissions(&gen_dir);
        }
        store::sync_parent(&root.join(CURRENT_REL))?;
        remove_journal(&journal_path)?;
        Ok(result)
    })();

    match result {
        Ok((xray_restarted, singbox_restarted, serve_restarted, hy2_rules_updated)) => {
            prune_old_generations(root, &gen_id);
            let argo_warning = (manage_services && config.argo.enabled && argo.is_none())
                .then(|| "Argo 使用外部连接器；本机未配置 Tunnel Token".to_owned());
            Ok(ApplyReport {
                generation_id: gen_id,
                generation_changed: !reuse_generation,
                direct_nodes: compiled.clients.direct_node_names.len(),
                singbox_nodes: compiled.clients.singbox_node_names.len(),
                xray_restarted,
                singbox_restarted,
                serve_restarted,
                hy2_rules_updated,
                argo_warning,
                firewall_warning: None,
            })
        }
        Err(error) => {
            let old_firewall = firewall_touched.then_some(journal.ufw.as_deref()).flatten();
            let restored = restore_deployment(root, ops, &journal, old_firewall).and_then(|()| {
                match remove_journal(&journal_path) {
                    Ok(()) => Ok(()),
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
                    Err(error) => Err(error.to_string()),
                }
            });
            let error = match restored {
                Ok(()) => match &revoke_shared_name {
                    Some(name) => ApplyError::System(format!(
                        "{error}；已回滚，旧订阅链接和旧节点可能仍然有效，请核对后使用“{name}”重试同一吊销"
                    )),
                    None => error,
                },
                Err(recovery) => ApplyError::System(format!(
                    "{error}；部署恢复失败: {recovery}（可重试 vsm recover）"
                )),
            };
            if !reuse_generation
                && store::current_generation(root)
                    .is_ok_and(|generation| generation.is_none_or(|m| m.id != gen_id))
            {
                let _ = fs::remove_dir_all(&gen_dir);
            }
            Err(error)
        }
    }
}

fn restore_deployment(
    root: &Path,
    ops: &dyn HostOps,
    journal: &DeploymentJournal,
    old_ufw: Option<&[String]>,
) -> Result<(), String> {
    let Some(units) = &journal.units else {
        return restore_backups(&journal.files);
    };
    let mut failures = Vec::new();
    let mut record = |result: Result<(), ApplyError>| {
        if let Err(error) = result {
            failures.push(error.to_string());
        }
    };

    // Release candidate listeners before starting any service with its old ports.
    for snap in units.iter().rev() {
        if (snap.switched && (snap.was_active || ops.unit_exists(root, snap.unit)))
            || (!snap.was_active && ops.is_active(snap.unit))
        {
            record(ops.systemctl(&["stop", snap.unit]));
        }
        // Remove new enablement links while their unit files are still present.
        if !snap.was_enabled && ops.is_enabled(snap.unit) {
            record(ops.systemctl(&["disable", snap.unit]));
        }
    }

    let files_restored = match restore_backups(&journal.files) {
        Ok(()) => true,
        Err(error) => {
            record(Err(ApplyError::System(error)));
            false
        }
    };
    record(ops.systemctl(&["daemon-reload"]));
    record(ops.restore_hy2(journal.hy2.as_ref(), journal.nft_table.as_deref()));

    if let Some(specs) = old_ufw
        && let Some(error) = ops.sync_ufw(specs)
    {
        record(Err(ApplyError::System(error)));
    }

    for snap in units.iter().filter(|_| files_restored) {
        if snap.was_enabled && !ops.is_enabled(snap.unit) {
            record(ops.systemctl(&["enable", snap.unit]));
        }
        if snap.was_active && (snap.switched || !ops.is_active(snap.unit)) {
            record(
                ops.systemctl(&["start", snap.unit])
                    .and_then(|()| ops.verify_unit_active(snap.unit)),
            );
        }
    }
    if failures.is_empty() {
        Ok(())
    } else {
        Err(failures.join("；"))
    }
}

#[allow(clippy::too_many_arguments)]
fn execute_differential_commit(
    root: &Path,
    config: &Config,
    old_config: Option<&Config>,
    secrets: &Secrets,
    previous_secrets: &Secrets,
    compiled: &CompiledDeployment,
    meta: &GenerationMeta,
    backups: &[FileBackup],
    old_hy2: Option<&Hy2RuleSpec>,
    new_hy2: Option<&Hy2RuleSpec>,
    ops: &dyn HostOps,
    unit_snapshots: Option<&mut [UnitSnapshot; 5]>,
    external_cert_changed: bool,
    argo: Option<&ArgoDeployment>,
    inject_failure: Option<FailureStage>,
) -> Result<(bool, bool, bool, bool), ApplyError> {
    let xray_json_changed =
        backups[3].bytes.as_deref() != compiled.xray_server.as_deref().map(str::as_bytes);
    let sb_json_changed =
        backups[4].bytes.as_deref() != compiled.singbox_server.as_deref().map(str::as_bytes);
    let vsm_unit_changed = backups[5].bytes.as_deref() != Some(UNIT_VSM.as_bytes());
    let isolated = secrets.isolated_subscriptions;
    let xray_unit_next = render_xray_unit(root, isolated);
    let xray_unit_changed = backups[6].bytes.as_deref() != Some(xray_unit_next.as_bytes());
    let sb_unit_next = render_singbox_unit(root, config, isolated);
    let sb_unit_non_hy2_changed = backups[7]
        .bytes
        .as_deref()
        .and_then(|b| std::str::from_utf8(b).ok())
        .is_none_or(|prev| strip_hy2_hooks(prev) != strip_hy2_hooks(&sb_unit_next));
    let sb_unit_changed = backups[7].bytes.as_deref() != Some(sb_unit_next.as_bytes());

    let xray_releases_https_port = !config.is_ip_mode()
        && !config.xray_fronts_443()
        && backups[3]
            .bytes
            .as_deref()
            .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(bytes).ok())
            .is_some_and(|doc| {
                doc["inbounds"].as_array().is_some_and(|inbounds| {
                    inbounds.iter().any(|inbound| {
                        inbound["tag"] == "sni-demux-443"
                            && inbound["port"] == config.server.https_port
                    })
                })
            });

    if backups
        .iter()
        .any(|backup| backup.path == root.join(CONFIG_REL))
        && Config::load(root).as_ref().ok() != Some(config)
    {
        config.save(root)?;
    }
    write_if_changed(
        &root.join(APPLIED_CONFIG_REL),
        &serde_json::to_vec(config).unwrap(),
        0o640,
    )?;
    if secrets != previous_secrets {
        secrets.save(root)?;
    }
    let auth = if secrets.isolated_subscriptions {
        let revocations = Revocations::load(root)?;
        let scoped_tokens = secrets
            .tokens
            .iter()
            .filter_map(|t| {
                let identity = t.node_credentials.as_ref()?;
                revocations
                    .status(&identity.id)
                    .is_none()
                    .then(|| store::ScopedToken {
                        token_sha256: store::hash_token(&t.token),
                        subscription_id: identity.id.clone(),
                    })
            })
            .collect();
        ServeAuth {
            token_sha256: Vec::new(),
            scoped_tokens: Some(scoped_tokens),
        }
    } else {
        ServeAuth {
            token_sha256: secrets
                .tokens
                .iter()
                .map(|t| store::hash_token(&t.token))
                .collect(),
            scoped_tokens: None,
        }
    };
    store::write_serve_auth(root, &auth)?;

    if let Some(doc) = &compiled.xray_server {
        store::ensure_dir_mode(&root.join("etc/vps-sub-meter/xray"), 0o750)?;
        store::write_atomic_preserving_owner(&root.join(XRAY_CONFIG_REL), doc.as_bytes(), 0o640)?;
    }
    if let Some(doc) = &compiled.singbox_server {
        store::ensure_dir_mode(&root.join("etc/vps-sub-meter/sing-box"), 0o750)?;
        write_if_changed(&root.join(SINGBOX_CONFIG_REL), doc.as_bytes(), 0o640)?;
    }
    write_systemd_units_for_credentials(root, config, isolated)?;
    if let Some(argo) = argo {
        write_if_changed(&root.join(ARGO_TOKEN_REL), &argo.token, 0o600)?;
        write_if_changed(&root.join(ARGO_INGRESS_REL), &argo.ingress, 0o600)?;
        write_if_changed(&root.join(UNIT_ARGO_REL), argo.unit.as_bytes(), 0o644)?;
    }

    let Some([serve, xray, singbox, renew_timer, connector]) = unit_snapshots else {
        return Ok((
            xray_json_changed,
            sb_json_changed,
            false,
            old_hy2 != new_hy2,
        ));
    };

    if inject_failure == Some(FailureStage::BeforeServiceSwitch) {
        return Err(ApplyError::System("注入失败: 服务切换前中止".into()));
    }

    if root == Path::new("/") {
        ops.fix_permissions(&root.join(VAR_DIR).join("generations").join(&meta.id));
    }

    let any_unit_changed = vsm_unit_changed
        || xray_unit_changed
        || sb_unit_changed
        || argo.is_some_and(|argo| argo.unit_changed)
        || backups[8].bytes.as_deref() != Some(UNIT_CERT_RENEW_SERVICE.as_bytes())
        || backups[9].bytes.as_deref() != Some(UNIT_CERT_RENEW_TIMER.as_bytes());
    if any_unit_changed {
        ops.systemctl(&["daemon-reload"])?;
    }

    if xray_releases_https_port && ops.is_active(xray.unit) {
        xray.switch(ops, &["stop"])?;
    }

    let serve_was_active = ops.is_active(serve.unit);
    let old_serve_pid = ops.main_pid(serve.unit);
    let serve_binary_changed = old_serve_pid.is_some_and(|pid| !ops.serve_binary_is_current(pid));
    let serve_needs_restart = !serve_was_active
        || serve_binary_changed
        || vsm_unit_changed
        || serve_listener_or_tls_changed(old_config, config);
    if !ops.is_enabled(serve.unit) {
        ops.systemctl(&["enable", serve.unit])?;
    }
    let serve_restarted = if serve_needs_restart {
        serve.switch(ops, &[if serve_was_active { "restart" } else { "start" }])?;
        ops.verify_serve_ready(root, config, old_serve_pid, true)?;
        true
    } else {
        if external_cert_changed {
            serve.switch(ops, &["reload"])?;
        }
        ops.verify_serve_ready(root, config, old_serve_pid, false)?;
        false
    };

    // Reconcile Hy2 nftables rules independently of sing-box restart.
    let hy2_spec_changed = old_hy2 != new_hy2;
    let hy2_drifted = !ops.hy2_rule_matches(new_hy2);
    let hy2_rules_updated = if hy2_spec_changed || hy2_drifted {
        match new_hy2 {
            Some(spec) => ops.apply_hy2(spec)?,
            None => ops.cleanup_hy2()?,
        }
        true
    } else {
        false
    };

    // Reconcile Xray & sing-box units strictly on actual server/unit/active drift.
    let xray_restarted = reconcile_core_unit(
        ops,
        root,
        xray,
        compiled.xray_server.is_some(),
        deployment_core_binary(root, Core::Xray, isolated),
        xray_json_changed
            || xray_unit_changed
            || (external_cert_changed
                && core_uses_certificate(config, "vps-sub-meter-xray.service")),
    )?;
    let sb_restarted = reconcile_core_unit(
        ops,
        root,
        singbox,
        compiled.singbox_server.is_some(),
        deployment_core_binary(root, Core::SingBox, isolated),
        sb_json_changed
            || sb_unit_non_hy2_changed
            || (external_cert_changed
                && core_uses_certificate(config, "vps-sub-meter-singbox.service")),
    )?;
    let listeners = config.enabled_listeners()?;
    for (unit, owner, enabled) in [
        (xray.unit, "xray", compiled.xray_server.is_some()),
        (singbox.unit, "sing-box", compiled.singbox_server.is_some()),
    ] {
        if enabled {
            let expected: Vec<_> = listeners
                .iter()
                .filter(|listener| listener.owner == owner)
                .cloned()
                .collect();
            ops.verify_core_ready(unit, &expected)?;
        }
    }
    if isolated && ops.is_live() && root == Path::new("/") {
        revocation::verify_controls(root, config).map_err(ApplyError::System)?;
    }

    if config.manages_acme() {
        if !ops.is_active(renew_timer.unit) || !ops.is_enabled(renew_timer.unit) {
            renew_timer.switch(ops, &["enable", "--now"])?;
        }
    } else if ops.unit_exists(root, renew_timer.unit)
        && (ops.is_active(renew_timer.unit) || ops.is_enabled(renew_timer.unit))
    {
        renew_timer.switch(ops, &["disable", "--now"])?;
    }

    if let Some(argo) = argo {
        if !ops.is_enabled(connector.unit) {
            ops.systemctl(&["enable", connector.unit])?;
        }
        let active = ops.is_active(connector.unit);
        let binary_changed = ops
            .main_pid(connector.unit)
            .is_some_and(|pid| !ops.core_binary_is_current(pid, &argo.binary));
        if argo.changed || !active || binary_changed {
            connector.switch(ops, &[if active { "restart" } else { "start" }])?;
        }
        ops.verify_argo_ready()?;
    } else if ops.is_active(connector.unit) || ops.is_enabled(connector.unit) {
        connector.switch(ops, &["disable", "--now"])?;
    }

    if inject_failure == Some(FailureStage::AfterServiceSwitch) {
        return Err(ApplyError::System("注入失败: 服务切换后验证中止".into()));
    }

    Ok((
        xray_restarted,
        sb_restarted,
        serve_restarted,
        hy2_rules_updated,
    ))
}

fn reconcile_core_unit(
    ops: &dyn HostOps,
    root: &Path,
    snapshot: &mut UnitSnapshot,
    enabled: bool,
    binary: Option<PathBuf>,
    config_or_unit_changed: bool,
) -> Result<bool, ApplyError> {
    let unit = snapshot.unit;
    if enabled {
        if !ops.is_enabled(unit) {
            ops.systemctl(&["enable", unit])?;
        }
        let active = ops.is_active(unit);
        let replaced_binary = ops
            .main_pid(unit)
            .zip(binary)
            .is_some_and(|(pid, binary)| !ops.core_binary_is_current(pid, &binary));
        if config_or_unit_changed || replaced_binary || !active {
            snapshot.switch(ops, &[if active { "restart" } else { "start" }])?;
            return Ok(true);
        }
    } else if ops.unit_exists(root, unit) && (ops.is_active(unit) || ops.is_enabled(unit)) {
        snapshot.switch(ops, &["disable", "--now"])?;
    }
    Ok(false)
}

fn preflight_kernels(
    root: &Path,
    xray: Option<&str>,
    singbox: Option<&str>,
    xray_bin: Option<&Path>,
    sb_bin: Option<&Path>,
    isolated: bool,
) -> Result<(), ApplyError> {
    let require = root == Path::new("/");
    let asset_dir = if require {
        PathBuf::from(host_state::resolve_xray_asset_unit_path(root))
    } else {
        host_state::resolve_xray_asset_dir(root)
    };
    for (doc_opt, bin_opt, is_xray, err_msg) in [
        (
            xray,
            xray_bin,
            true,
            "未找到 xray 二进制，请先运行 cores.sh",
        ),
        (
            singbox,
            sb_bin,
            false,
            "未找到 sing-box 二进制，请先运行 cores.sh",
        ),
    ] {
        let Some(doc) = doc_opt else { continue };
        match bin_opt {
            Some(bin) => {
                if require {
                    let user = if is_xray { "xray" } else { "sing-box" };
                    let exec_path = if isolated {
                        format!("/{}/{}", revocation::CORE_DIR, user)
                    } else {
                        host_state::resolve_core_unit_exec_path(root, user)
                    };
                    if Path::new(&exec_path) != bin {
                        return Err(ApplyError::System(format!(
                            "登记的 {user} 服务二进制不可用: {exec_path}"
                        )));
                    }
                    check_service_access(user, "-x", Path::new(&exec_path))?;
                    if is_xray
                        && (asset_dir.exists()
                            || doc.contains("geoip:")
                            || doc.contains("geosite:"))
                    {
                        check_service_access(user, "-x", &asset_dir)?;
                        for name in ["geoip.dat", "geosite.dat"] {
                            let asset = asset_dir.join(name);
                            if asset.exists() {
                                check_service_access(user, "-r", &asset)?;
                            }
                        }
                    }
                }
                check_kernel_config_with_asset(bin, is_xray, doc, is_xray.then_some(&asset_dir))?;
            }
            None if require => return Err(ApplyError::System(err_msg.into())),
            None => {}
        }
    }
    Ok(())
}

fn check_service_access(user: &str, mode: &str, path: &Path) -> Result<(), ApplyError> {
    let status = Command::new("runuser")
        .args(["-u", user, "--", "/usr/bin/test", mode])
        .arg(path)
        .status()?;
    if !status.success() {
        return Err(ApplyError::System(format!(
            "服务用户 {user} 无法访问 {}（检查 {mode} 失败）",
            path.display()
        )));
    }
    Ok(())
}

fn write_client_bundle(dir: &Path, bundle: &ClientBundle) -> Result<Vec<String>, ApplyError> {
    store::ensure_dir_mode(dir, 0o750)?;
    let mut files = Vec::new();
    for (format, body) in bundle.artifacts() {
        store::write_atomic(&dir.join(format.filename), body.as_bytes(), 0o640)?;
        files.push(format.filename.to_owned());
    }
    Ok(files)
}

fn bundle_filenames(bundle: &ClientBundle) -> Vec<String> {
    bundle
        .artifacts()
        .map(|(format, _)| format.filename.to_owned())
        .collect()
}

pub(crate) fn generation_matches(
    root: &Path,
    meta: &GenerationMeta,
    compiled: &CompiledDeployment,
) -> bool {
    let dir = root.join(VAR_DIR).join("generations").join(&meta.id);
    !meta.isolated_subscriptions
        && matches_bundle(&dir, &compiled.clients, &meta.files)
        && match &compiled.argo_clients {
            Some(argo) => matches_bundle(&dir.join("argo"), argo, &meta.argo_files),
            None => meta.argo_files.is_empty(),
        }
}

fn matches_bundle(dir: &Path, bundle: &ClientBundle, files: &[String]) -> bool {
    bundle_filenames(bundle) == files
        && bundle.artifacts().all(|(format, body)| {
            store::read_no_follow(&dir.join(format.filename))
                .is_ok_and(|bytes| bytes == body.as_bytes())
        })
}

fn scoped_generation_matches(
    root: &Path,
    meta: &GenerationMeta,
    bundles: &ScopedBundles,
    compiled: &CompiledDeployment,
) -> bool {
    if !meta.isolated_subscriptions
        || meta.files != bundle_filenames(&compiled.clients)
        || meta.argo_files
            != compiled
                .argo_clients
                .as_ref()
                .map_or_else(Vec::new, bundle_filenames)
    {
        return false;
    }
    let dir = root
        .join(VAR_DIR)
        .join("generations")
        .join(&meta.id)
        .join("subscriptions");
    if fs::read_dir(&dir).map_or(true, |entries| entries.count() != bundles.len()) {
        return false;
    }
    bundles.iter().all(|(id, (direct, argo))| {
        let path = dir.join(id);
        matches_bundle(&path, direct, &meta.files)
            && argo
                .as_ref()
                .is_none_or(|argo| matches_bundle(&path.join("argo"), argo, &meta.argo_files))
    })
}

fn write_if_changed(path: &Path, contents: &[u8], mode: u32) -> std::io::Result<()> {
    if store::read_no_follow(path).is_ok_and(|old| old == contents) {
        return Ok(());
    }
    store::write_atomic_preserving_owner(path, contents, mode)
}

pub fn update_tokens(
    root: &Path,
    update: impl FnOnce(&mut Vec<crate::secrets::SubscriptionToken>) -> Result<(), String>,
) -> Result<(), ApplyError> {
    let _lock = store::lock_exclusive(&root.join(VAR_DIR))?;
    let mut secrets = Secrets::load_or_default(root)?;
    let mut auth = store::read_serve_auth(root)
        .map_err(|e| ApplyError::System(format!("serve-auth.json 不可用: {e}")))?;
    require_shared_subscription_credentials(root, &secrets)?;
    update(&mut secrets.tokens).map_err(ApplyError::System)?;
    auth.token_sha256 = secrets
        .tokens
        .iter()
        .map(|t| store::hash_token(&t.token))
        .collect();

    let previous = backup(root, crate::secrets::SECRETS_REL, 0o600)?;
    secrets.save(root)?;
    store::write_serve_auth(root, &auth)
        .map_err(|error| restore_files(&[previous], ApplyError::Io(error)))
}

// These deployment paths restart cores or only update the HTTP authorization
// file. They cannot apply changes to an isolated proxy credential safely.
fn require_shared_subscription_credentials(
    root: &Path,
    secrets: &Secrets,
) -> Result<(), ApplyError> {
    if secrets.isolated_subscriptions
        || secrets.tokens.iter().any(|t| t.node_credentials.is_some())
        || store::read_serve_auth(root).is_ok_and(|auth| auth.scoped_tokens.is_some())
    {
        return Err(ApplyError::System(
            "独立节点凭据需要支持会话吊销的内核控制接口".into(),
        ));
    }
    Ok(())
}

#[derive(serde::Serialize, serde::Deserialize)]
struct FileBackup {
    path: PathBuf,
    bytes: Option<Vec<u8>>,
    mode: u32,
}

fn backup(root: &Path, relative: &str, mode: u32) -> std::io::Result<FileBackup> {
    backup_path(root.join(relative), mode)
}

fn backup_path(path: PathBuf, mode: u32) -> std::io::Result<FileBackup> {
    let bytes = match store::read_no_follow(&path) {
        Ok(bytes) => Some(bytes),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error),
    };
    Ok(FileBackup { path, bytes, mode })
}

fn restore_files(backups: &[FileBackup], error: ApplyError) -> ApplyError {
    match restore_backups(backups) {
        Ok(()) => error,
        Err(failures) => ApplyError::System(format!("{error}，回滚失败: {failures}")),
    }
}

fn restore_backups(backups: &[FileBackup]) -> Result<(), String> {
    let failures: Vec<_> = backups
        .iter()
        .filter_map(|backup| {
            let result = match &backup.bytes {
                Some(bytes) if store::read_no_follow(&backup.path).as_ref().ok() == Some(bytes) => {
                    Ok(())
                }
                Some(bytes) => {
                    store::write_atomic_preserving_owner(&backup.path, bytes, backup.mode)
                }
                None => match fs::remove_file(&backup.path) {
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
                    result => result,
                },
            };
            result
                .err()
                .map(|error| format!("{}: {error}", backup.path.display()))
        })
        .collect();
    if failures.is_empty() {
        Ok(())
    } else {
        Err(failures.join("；"))
    }
}

pub fn write_systemd_units(root: &Path, config: &Config) -> Result<(), ApplyError> {
    let isolated = Secrets::load_or_default(root)?.isolated_subscriptions;
    write_systemd_units_for_credentials(root, config, isolated)
}

fn write_systemd_units_for_credentials(
    root: &Path,
    config: &Config,
    isolated: bool,
) -> Result<(), ApplyError> {
    let unit_dir = root.join("etc/systemd/system");
    fs::create_dir_all(&unit_dir)?;

    store::write_atomic(
        &unit_dir.join("vps-sub-meter.service"),
        UNIT_VSM.as_bytes(),
        0o644,
    )?;
    let xray_unit = render_xray_unit(root, isolated);
    store::write_atomic(
        &unit_dir.join("vps-sub-meter-xray.service"),
        xray_unit.as_bytes(),
        0o644,
    )?;

    let sb_unit = render_singbox_unit(root, config, isolated);
    store::write_atomic(
        &unit_dir.join("vps-sub-meter-singbox.service"),
        sb_unit.as_bytes(),
        0o644,
    )?;
    store::write_atomic(
        &unit_dir.join("vps-sub-meter-cert-renew.service"),
        UNIT_CERT_RENEW_SERVICE.as_bytes(),
        0o644,
    )?;
    store::write_atomic(
        &unit_dir.join("vps-sub-meter-cert-renew.timer"),
        UNIT_CERT_RENEW_TIMER.as_bytes(),
        0o644,
    )?;
    Ok(())
}

// Fix executable and asset traversal before preflight or an interrupted rollback starts a unit.
#[cfg(unix)]
fn fix_runtime_permissions() -> Result<(), ApplyError> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt, lchown};

    let lib = Path::new("/usr/local/lib/vps-sub-meter");
    let legacy_assets = Path::new("/usr/local/share/xray");
    let paths = [
        (lib.to_owned(), 0o755),
        (lib.join("defaults"), 0o755),
        (lib.join("bin"), 0o755),
        (lib.join("revocable"), 0o755),
        (lib.join("share"), 0o755),
        (lib.join("share/xray"), 0o755),
        (lib.join("share/xray/geoip.dat"), 0o644),
        (lib.join("share/xray/geosite.dat"), 0o644),
        (legacy_assets.to_owned(), 0o755),
        (PathBuf::from("/etc/sysctl.d/99-vps-sub-meter.conf"), 0o644),
    ];
    for (path, mode) in paths {
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        if meta.is_symlink() && (mode == 0o644 || !path.starts_with(lib)) {
            continue;
        }
        if (mode == 0o755 && !meta.is_dir()) || (mode == 0o644 && !meta.is_file()) {
            return Err(ApplyError::System(format!(
                "运行路径类型无效: {}",
                path.display()
            )));
        }
        if meta.uid() != 0 || meta.gid() != 0 {
            lchown(&path, Some(0), Some(0))?;
        }
        if meta.mode() & 0o7777 != mode {
            fs::set_permissions(path, fs::Permissions::from_mode(mode))?;
        }
    }
    Ok(())
}

#[cfg(not(unix))]
fn fix_runtime_permissions() -> Result<(), ApplyError> {
    Ok(())
}

pub(crate) fn fix_live_permissions(gen_dir: &Path) {
    store::chown_name(Path::new("/etc/vps-sub-meter"), Some("root"), Some("root"));
    store::chown_name(
        Path::new("/etc/vps-sub-meter/config.toml"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_name(
        Path::new("/etc/vps-sub-meter/argo-ips.txt"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_tree(
        Path::new("/etc/vps-sub-meter/templates"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_name(
        Path::new("/var/lib/vps-sub-meter"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_name(
        Path::new("/var/lib/vps-sub-meter/generations"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_tree(gen_dir, Some("root"), Some("vps-sub-meter"));
    store::chown_name(
        Path::new("/var/lib/vps-sub-meter/current.json"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_name(
        Path::new("/").join(APPLIED_CONFIG_REL).as_path(),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_name(
        Path::new("/var/lib/vps-sub-meter/serve-auth.json"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_name(
        Path::new("/var/lib/vps-sub-meter/cert-renew-status.json"),
        Some("root"),
        Some("vps-sub-meter"),
    );
    store::chown_tree(
        Path::new("/etc/vps-sub-meter/xray"),
        Some("root"),
        Some("xray"),
    );
    store::chown_tree(
        Path::new("/etc/vps-sub-meter/sing-box"),
        Some("root"),
        Some("sing-box"),
    );
    store::chown_tree(
        Path::new("/var/lib/vps-sub-meter/certificates"),
        Some("root"),
        Some("vsm-cert"),
    );
}

/// Collects TCP/UDP port and range specs required by enabled services for firewall sync.
pub(crate) fn collect_firewall_ports(config: &Config) -> Vec<String> {
    let mut specs = Vec::new();
    let mut push = |spec: String| {
        if !specs.contains(&spec) {
            specs.push(spec);
        }
    };
    for listener in config.enabled_listeners().unwrap_or_default() {
        if listener.bind != "0.0.0.0" || listener.port == 0 || listener.purpose.starts_with("argo-")
        {
            continue;
        }
        let transport = match listener.transport {
            crate::config::Transport::Tcp => "tcp",
            crate::config::Transport::Udp => "udp",
        };
        let port = listener.port;
        let spec = match listener.end_port {
            Some(end) => format!("{port}:{end}/{transport}"),
            None => format!("{port}/{transport}"),
        };
        push(spec);
    }
    specs
}

fn prune_old_generations(root: &Path, keep_id: &str) {
    let dir = root.join(VAR_DIR).join("generations");
    let Ok(entries) = fs::read_dir(&dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(id) = name.to_str() else { continue };
        if id == keep_id {
            continue;
        }
        if let Ok(meta) = entry.metadata()
            && let Ok(elapsed) = meta.modified().and_then(|m| {
                m.elapsed()
                    .map_err(|e| std::io::Error::other(e.to_string()))
            })
            && elapsed.as_secs() > 300
        {
            let _ = fs::remove_dir_all(entry.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::collections::BTreeMap;

    struct FakeHostOps {
        active: RefCell<BTreeMap<String, bool>>,
        enabled: RefCell<BTreeMap<String, bool>>,
        pids: RefCell<BTreeMap<String, u32>>,
        hy2: RefCell<Option<Hy2RuleSpec>>,
        calls: RefCell<Vec<String>>,
        fail_command: Option<&'static str>,
        ufw_failure: RefCell<Option<String>>,
        serve_binary_current: bool,
    }

    impl FakeHostOps {
        fn new() -> Self {
            Self {
                active: RefCell::new(BTreeMap::new()),
                enabled: RefCell::new(BTreeMap::new()),
                pids: RefCell::new(BTreeMap::new()),
                hy2: RefCell::new(None),
                calls: RefCell::new(Vec::new()),
                fail_command: None,
                ufw_failure: RefCell::new(None),
                serve_binary_current: true,
            }
        }
    }

    impl HostOps for FakeHostOps {
        fn is_live(&self) -> bool {
            false
        }
        fn manage_in_sandbox(&self) -> bool {
            true
        }
        fn systemctl(&self, args: &[&str]) -> Result<(), ApplyError> {
            let command = args.join(" ");
            self.calls.borrow_mut().push(format!("systemctl {command}"));
            if self.fail_command == Some(command.as_str()) {
                return Err(ApplyError::System(format!("模拟 systemctl {command} 失败")));
            }
            let cmd = args.first().copied().unwrap_or("");
            if cmd == "enable" {
                let mut idx = 1;
                let mut start_now = false;
                if args.get(1) == Some(&"--now") {
                    start_now = true;
                    idx = 2;
                }
                if let Some(u) = args.get(idx) {
                    self.enabled.borrow_mut().insert((*u).to_owned(), true);
                    if start_now {
                        self.active.borrow_mut().insert((*u).to_owned(), true);
                    }
                }
            } else if cmd == "disable" {
                let mut idx = 1;
                let mut stop_now = false;
                if args.get(1) == Some(&"--now") {
                    stop_now = true;
                    idx = 2;
                }
                if let Some(u) = args.get(idx) {
                    self.enabled.borrow_mut().insert((*u).to_owned(), false);
                    if stop_now {
                        self.active.borrow_mut().insert((*u).to_owned(), false);
                    }
                }
            } else if cmd == "start" || cmd == "restart" {
                if let Some(u) = args.get(1) {
                    self.active.borrow_mut().insert((*u).to_owned(), true);
                    let next_pid = self.pids.borrow().get(*u).copied().unwrap_or(100) + 1;
                    self.pids.borrow_mut().insert((*u).to_owned(), next_pid);
                }
            } else if cmd == "stop"
                && let Some(u) = args.get(1)
            {
                self.active.borrow_mut().insert((*u).to_owned(), false);
            }
            Ok(())
        }
        fn is_active(&self, unit: &str) -> bool {
            *self.active.borrow().get(unit).unwrap_or(&false)
        }
        fn is_enabled(&self, unit: &str) -> bool {
            *self.enabled.borrow().get(unit).unwrap_or(&false)
        }
        fn unit_exists(&self, root: &Path, unit: &str) -> bool {
            root.join("etc/systemd/system").join(unit).exists()
        }
        fn main_pid(&self, unit: &str) -> Option<u32> {
            self.pids.borrow().get(unit).copied()
        }
        fn apply_hy2(&self, spec: &Hy2RuleSpec) -> Result<(), ApplyError> {
            self.calls
                .borrow_mut()
                .push(format!("apply-hy2 {} {}", spec.range, spec.target_port));
            *self.hy2.borrow_mut() = Some(spec.clone());
            Ok(())
        }
        fn cleanup_hy2(&self) -> Result<(), ApplyError> {
            self.calls.borrow_mut().push("cleanup-hy2".into());
            *self.hy2.borrow_mut() = None;
            Ok(())
        }
        fn hy2_rule_matches(&self, expected: Option<&Hy2RuleSpec>) -> bool {
            self.hy2.borrow().as_ref() == expected
        }
        fn serve_binary_is_current(&self, _pid: u32) -> bool {
            self.serve_binary_current
        }

        fn sync_ufw(&self, specs: &[String]) -> Option<String> {
            self.calls
                .borrow_mut()
                .push(format!("sync-ufw {}", specs.join(" ")));
            self.ufw_failure.borrow_mut().take()
        }
        fn fix_permissions(&self, _gen_dir: &Path) {}
        fn sync_external_cert(
            &self,
            sni: &str,
            cert: &str,
            key: &str,
            cert_base: &Path,
        ) -> Result<(), ApplyError> {
            let paths = render::external_cert_paths(cert_base, sni);
            fs::create_dir_all(Path::new(&paths.fullchain).parent().unwrap())?;
            fs::copy(cert, paths.fullchain)?;
            fs::copy(key, paths.privkey)?;
            Ok(())
        }
        fn verify_serve_ready(
            &self,
            _root: &Path,
            _config: &Config,
            _old_pid: Option<u32>,
            _restarted: bool,
        ) -> Result<(), ApplyError> {
            Ok(())
        }
        fn verify_unit_active(&self, unit: &str) -> Result<(), ApplyError> {
            if self.is_active(unit) {
                Ok(())
            } else {
                Err(ApplyError::System(format!("{unit} inactive")))
            }
        }
    }

    #[test]
    fn manual_listener_edit_uses_applied_state_and_repeated_apply_keeps_generation() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut config = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        config.save(root).unwrap();
        crate::test_secrets::fixture(&config).save(root).unwrap();
        let ops = FakeHostOps::new();
        let first = apply_with_ops(root, None, None, &ops, None).unwrap();
        config.server.extra_https_port = Some(28443);
        config.save(root).unwrap();
        let preview = crate::plan::build_plan(root, root, &config, false).unwrap();
        assert!(
            preview
                .services
                .iter()
                .any(|entry| entry.unit == MANAGED_UNITS[0] && entry.action == "restart")
        );
        assert!(
            preview
                .artifacts
                .iter()
                .any(|entry| entry.kind == "client_generation" && entry.action == "unchanged")
        );

        let applied = apply_with_ops(root, None, None, &ops, None).unwrap();
        assert!(applied.serve_restarted);
        assert_eq!(applied.generation_id, first.generation_id);
        assert_eq!(store::applied_config(root).unwrap(), Some(config));
        let repeated = apply_with_ops(root, None, None, &ops, None).unwrap();
        assert!(!repeated.serve_restarted);
        assert!(!repeated.generation_changed);
        assert_eq!(repeated.generation_id, first.generation_id);
    }

    #[test]
    fn shared_revocation_rolls_back_both_cores_and_can_be_retried() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.save(root).unwrap();
        let mut secrets = crate::test_secrets::fixture(&cfg);
        let mut phone = secrets.tokens[0].clone();
        phone.name = "phone".into();
        phone.token = random_urlsafe(32).unwrap();
        secrets.tokens.push(phone);
        secrets.save(root).unwrap();
        let ops = FakeHostOps::new();
        apply_with_ops(root, None, None, &ops, None).unwrap();
        let snapshot = || {
            [
                crate::secrets::SECRETS_REL,
                SERVE_AUTH_REL,
                CURRENT_REL,
                XRAY_CONFIG_REL,
                SINGBOX_CONFIG_REL,
            ]
            .map(|path| fs::read(root.join(path)).unwrap())
        };
        let before = snapshot();
        let revoke = |failure| {
            apply_with_keys(
                root,
                DeploymentInput {
                    subscription_edit: Some(SubscriptionEdit::RevokeShared("phone".into())),
                    ..Default::default()
                },
                &ops,
                failure,
            )
        };
        assert!(revoke(Some(FailureStage::DuringGenerationPublish)).is_err());
        assert_eq!(snapshot(), before);
        assert!(!root.join(store::DEPLOYMENT_JOURNAL_REL).exists());
        let result = revoke(None).unwrap();
        assert!(result.xray_restarted && result.singbox_restarted);
        assert!(!result.serve_restarted);
    }

    #[test]
    fn interrupted_deployment_restores_the_saved_files_before_allowing_other_writes() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let target = root.join(CURRENT_REL);
        store::write_atomic(&target, b"previous", 0o640).unwrap();
        let journal = DeploymentJournal {
            files: vec![backup(root, CURRENT_REL, 0o640).unwrap()],
            units: None,
            hy2: None,
            nft_table: None,
            ufw: None,
        };
        let path = root.join(store::DEPLOYMENT_JOURNAL_REL);
        store::write_atomic(&path, &serde_json::to_vec(&journal).unwrap(), 0o600).unwrap();
        store::write_atomic(&target, b"interrupted", 0o640).unwrap();
        assert!(store::lock_exclusive(&root.join(VAR_DIR)).is_err());
        assert!(recover(root).unwrap());
        assert_eq!(fs::read(&target).unwrap(), b"previous");
        assert!(!path.exists());
        assert!(!recover(root).unwrap());
        assert!(store::lock_exclusive(&root.join(VAR_DIR)).is_ok());
    }

    #[test]
    fn failed_connector_and_firewall_changes_keep_the_previous_generation() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let config = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        config.save(root).unwrap();
        crate::test_secrets::fixture(&config).save(root).unwrap();
        let mut ops = FakeHostOps::new();
        let first = apply_with_ops(root, None, None, &ops, None).unwrap();
        let mut argo = config.clone();
        argo.argo.enabled = true;
        argo.argo.tunnel_domain = "tunnel.example.com".into();
        argo.argo.sub_domain = "tunnel.example.com".into();
        let input = || DeploymentInput {
            candidate: Some(argo.clone()),
            argo_token: Some("test-token"),
            ..DeploymentInput::default()
        };

        ops.fail_command = Some("start vps-sub-meter-argo.service");
        assert!(apply_with_keys(root, input(), &ops, None).is_err());
        assert!(!root.join(ARGO_TOKEN_REL).exists());
        assert_eq!(Config::load(root).unwrap(), config);
        assert_eq!(
            store::current_generation(root).unwrap().unwrap().id,
            first.generation_id
        );

        ops.fail_command = None;
        *ops.ufw_failure.borrow_mut() = Some("UFW test failure".into());
        assert!(apply_with_keys(root, input(), &ops, None).is_err());
        assert!(!root.join(ARGO_TOKEN_REL).exists());
        assert!(!ops.is_active(ARGO_SERVICE));
        assert_eq!(
            store::current_generation(root).unwrap().unwrap().id,
            first.generation_id
        );
        assert!(!root.join(store::DEPLOYMENT_JOURNAL_REL).exists());

        apply_with_keys(root, input(), &ops, None).unwrap();
        assert!(ops.is_active(ARGO_SERVICE));
        let ingress: serde_json::Value =
            serde_json::from_slice(&fs::read(root.join(ARGO_INGRESS_REL)).unwrap()).unwrap();
        assert_eq!(ingress["ingress"][0]["hostname"], "tunnel.example.com");
        apply_with_ops(root, Some(config), None, &ops, None).unwrap();
        assert!(!ops.is_active(ARGO_SERVICE));
        assert!(!ops.is_enabled(ARGO_SERVICE));
    }

    #[test]
    fn argo_ips_update_rolls_back_with_config_and_generation() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        crate::test_secrets::fixture(&cfg).save(root).unwrap();
        let ops = FakeHostOps::new();
        let previous = apply_with_ops(root, Some(cfg.clone()), None, &ops, None).unwrap();
        let path = host_state::resolve_under_root(root, &cfg.argo.preferred_ips_file);
        fs::write(&path, "104.16.0.1#HK\n").unwrap();
        let revision = store::config_revision(root).unwrap();
        let mut candidate = cfg.clone();
        candidate.profile_name = "Candidate profile".into();
        let contents = "104.17.0.1#US\n";

        for (expected_revision, failure) in [
            ("stale revision", None),
            (
                revision.as_str(),
                Some(FailureStage::DuringGenerationPublish),
            ),
        ] {
            let result = apply_with_keys(
                root,
                DeploymentInput {
                    candidate: Some(candidate.clone()),
                    argo_ips: Some(contents),
                    revision: Some(expected_revision),
                    ..DeploymentInput::default()
                },
                &ops,
                failure,
            );
            assert!(result.is_err());
            assert_eq!(Config::load(root).unwrap(), cfg);
            assert_eq!(fs::read_to_string(&path).unwrap(), "104.16.0.1#HK\n");
            assert_eq!(
                store::current_generation(root).unwrap().unwrap().id,
                previous.generation_id
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn failed_external_certificate_publication_restores_previous_certificate_and_generation() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.server.cert_mode = crate::config::CertMode::External;
        let cert_source = root.join("source.pem");
        let key_source = root.join("source.key");
        fs::write(&cert_source, "old certificate").unwrap();
        fs::write(&key_source, "old key").unwrap();
        cfg.server.external_cert_path = Some(cert_source.to_str().unwrap().into());
        cfg.server.external_key_path = Some(key_source.to_str().unwrap().into());
        crate::test_secrets::fixture(&cfg).save(root).unwrap();
        let ops = FakeHostOps::new();
        let previous = apply_with_ops(root, Some(cfg.clone()), None, &ops, None).unwrap();
        assert!(!ops.is_active("vps-sub-meter-cert-renew.timer"));
        fs::write(&cert_source, "new certificate").unwrap();
        fs::write(&key_source, "new key").unwrap();
        let failed = apply_with_ops(
            root,
            Some(cfg.clone()),
            None,
            &ops,
            Some(FailureStage::DuringGenerationPublish),
        );
        assert!(failed.is_err());
        let managed = render::cert_paths(root, &cfg);
        assert_eq!(
            fs::read_to_string(managed.fullchain).unwrap(),
            "old certificate"
        );
        assert_eq!(fs::read_to_string(managed.privkey).unwrap(), "old key");
        assert_eq!(Config::load(root).unwrap(), cfg);
        assert_eq!(
            store::current_generation(root).unwrap().unwrap().id,
            previous.generation_id
        );
        assert!(ops.is_active("vps-sub-meter.service"));
    }

    #[test]
    fn differential_apply_avoids_restarts_on_template_edit_and_updates_hy2_rules_without_restarting_singbox()
     {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.save(root).unwrap();
        crate::test_secrets::fixture(&cfg).save(root).unwrap();

        let mut ops = FakeHostOps::new();
        let rep1 = apply_with_ops(root, None, None, &ops, None).unwrap();
        assert!(rep1.serve_restarted);
        assert!(rep1.xray_restarted);
        assert!(rep1.singbox_restarted);
        assert!(rep1.hy2_rules_updated);

        // 1. Editing only client template: new generation publishes with ZERO service restarts!
        ops.calls.borrow_mut().clear();
        let tpl_dir = root.join("etc/vps-sub-meter/templates");
        fs::create_dir_all(&tpl_dir).unwrap();
        fs::write(
            tpl_dir.join("mihomo.yaml"),
            include_str!("../templates/mihomo.yaml")
                .replace("mixed-port: 7890", "mixed-port: 7891"),
        )
        .unwrap();
        let rep2 = apply_with_ops(root, None, None, &ops, None).unwrap();
        assert_ne!(rep2.generation_id, rep1.generation_id);
        assert!(!rep2.serve_restarted);
        assert!(!rep2.xray_restarted);
        assert!(!rep2.singbox_restarted);
        assert!(!rep2.hy2_rules_updated);

        // 2. Editing only Hy2 hop_range: updates nft rules and unit without restarting sing-box!
        ops.calls.borrow_mut().clear();
        let mut hy2_cfg = cfg.clone();
        hy2_cfg.nodes.hysteria2_hop.hop_range = Some("31000-35000".into());
        let rep3 = apply_with_ops(root, Some(hy2_cfg.clone()), None, &ops, None).unwrap();
        assert!(rep3.hy2_rules_updated);
        assert!(!rep3.singbox_restarted);
        assert!(!rep3.xray_restarted);
        assert!(!rep3.serve_restarted);
        assert_eq!(ops.hy2.borrow().as_ref().unwrap().range, "31000-35000");

        ops.serve_binary_current = false;
        let updated = apply_with_ops(root, None, None, &ops, None).unwrap();
        assert!(updated.serve_restarted);
        assert!(!updated.xray_restarted);
        assert!(!updated.singbox_restarted);
        ops.serve_binary_current = true;

        // 3. Runtime drift (e.g. sing-box stopped + hy2 nft table wiped): repeat apply heals both!
        ops.active
            .borrow_mut()
            .insert("vps-sub-meter-singbox.service".into(), false);
        *ops.hy2.borrow_mut() = None;
        let rep4 = apply_with_ops(root, None, None, &ops, None).unwrap();
        assert!(rep4.singbox_restarted);
        assert!(rep4.hy2_rules_updated);
        assert!(ops.is_active("vps-sub-meter-singbox.service"));
        assert_eq!(ops.hy2.borrow().as_ref().unwrap().range, "31000-35000");

        // 4. Failures during service switch or generation publish roll back files, Hy2 rules, and active/disabled states!
        let mut broken_cfg = hy2_cfg.clone();
        broken_cfg.nodes.hysteria2_hop.hop_range = Some("32000-35000".into());
        broken_cfg.nodes.anytls_tcp.port = 24443;
        for stage in [
            FailureStage::BeforeServiceSwitch,
            FailureStage::AfterServiceSwitch,
            FailureStage::DuringGenerationPublish,
        ] {
            ops.calls.borrow_mut().clear();
            let old_config = fs::read(root.join(SINGBOX_CONFIG_REL)).unwrap();
            let err = apply_with_ops(root, Some(broken_cfg.clone()), None, &ops, Some(stage))
                .unwrap_err();
            assert!(!err.to_string().is_empty());
            assert_eq!(Config::load(root).unwrap(), hy2_cfg);
            assert_eq!(fs::read(root.join(SINGBOX_CONFIG_REL)).unwrap(), old_config);
            assert_eq!(ops.hy2.borrow().as_ref().unwrap().range, "31000-35000");
            assert_eq!(
                store::current_generation(root).unwrap().unwrap().id,
                rep4.generation_id
            );
            assert!(ops.is_active("vps-sub-meter.service"));
            assert!(ops.is_active("vps-sub-meter-singbox.service"));
            let calls = ops.calls.borrow();
            assert!(
                !calls
                    .iter()
                    .any(|call| call == "systemctl restart vps-sub-meter.service")
            );
            let singbox_switches: Vec<_> = calls
                .iter()
                .filter(|call| call.ends_with(" vps-sub-meter-singbox.service"))
                .map(String::as_str)
                .collect();
            if stage == FailureStage::BeforeServiceSwitch {
                assert!(singbox_switches.is_empty());
            } else {
                assert_eq!(
                    singbox_switches,
                    [
                        "systemctl restart vps-sub-meter-singbox.service",
                        "systemctl stop vps-sub-meter-singbox.service",
                        "systemctl start vps-sub-meter-singbox.service",
                    ]
                );
            }
        }
    }

    #[test]
    fn failed_core_disable_keeps_the_previous_generation() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        crate::test_secrets::fixture(&cfg).save(root).unwrap();
        let mut ops = FakeHostOps::new();
        let previous = apply_with_ops(root, Some(cfg.clone()), None, &ops, None).unwrap();

        let mut candidate = cfg.clone();
        candidate.nodes.anytls_tcp.enabled = false;
        candidate.nodes.hysteria2_hop.enabled = false;
        candidate.nodes.tuic_bbr.enabled = false;
        ops.fail_command = Some("disable --now vps-sub-meter-singbox.service");
        let error = apply_with_ops(root, Some(candidate), None, &ops, None).unwrap_err();

        assert!(error.to_string().contains("disable --now"));
        assert_eq!(Config::load(root).unwrap(), cfg);
        assert_eq!(
            store::current_generation(root).unwrap().unwrap().id,
            previous.generation_id
        );
        assert!(ops.is_active("vps-sub-meter-singbox.service"));
        assert!(ops.is_enabled("vps-sub-meter-singbox.service"));
    }

    #[test]
    fn rollback_releases_xray_https_port_before_restoring_direct_https() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.nodes.vless_reality_pqc.enabled = false;
        let mut candidate = cfg.clone();
        candidate.nodes.vless_reality_pqc.enabled = true;
        assert!(!cfg.xray_fronts_443());
        assert!(candidate.xray_fronts_443());
        crate::test_secrets::fixture(&candidate).save(root).unwrap();
        let ops = FakeHostOps::new();
        apply_with_ops(root, Some(cfg.clone()), None, &ops, None).unwrap();
        ops.calls.borrow_mut().clear();

        apply_with_ops(
            root,
            Some(candidate),
            None,
            &ops,
            Some(FailureStage::DuringGenerationPublish),
        )
        .unwrap_err();

        let calls = ops.calls.borrow();
        let stop_xray = calls
            .iter()
            .position(|call| call == "systemctl stop vps-sub-meter-xray.service")
            .unwrap();
        let restore_https = calls
            .iter()
            .position(|call| call == "systemctl start vps-sub-meter.service")
            .unwrap();
        assert!(stop_xray < restore_https);
        assert_eq!(Config::load(root).unwrap(), cfg);
        assert!(ops.is_active("vps-sub-meter-xray.service"));
        assert!(ops.is_active("vps-sub-meter.service"));
    }

    #[test]
    fn apply_all_generates_sanitized_runtime_files_and_systemd_units_in_sandbox() {
        let dir = tempfile::tempdir().unwrap();
        let mut cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.argo.enabled = true;
        cfg.argo.tunnel_domain = "argo.example.com".into();
        cfg.argo.sub_domain = "sub.example.com".into();
        cfg.save(dir.path()).unwrap();

        let sec = crate::test_secrets::fixture(&cfg);
        sec.save(dir.path()).unwrap();

        let report = apply_all(dir.path()).unwrap();
        assert_eq!(report.direct_nodes, 5);
        assert_eq!(report.singbox_nodes, 3);

        // Client generations must not leak server private keys.
        let clash =
            store::read_generation_file(dir.path(), &report.generation_id, false, "clash.yaml")
                .unwrap()
                .unwrap();
        assert!(!clash.contains(&sec.vless_reality_pqc.x25519_private_key));
        assert!(!clash.contains(&sec.vless_reality_pqc.mldsa65_seed));

        // Precompiled Argo generation is also written under generations/<id>/argo/.
        let argo_clash =
            store::read_generation_file(dir.path(), &report.generation_id, true, "clash.yaml")
                .unwrap();
        assert!(argo_clash.is_some());

        // serve-auth.json must store only token SHA-256 hashes, not raw tokens or argo_ws secrets.
        let auth_text = fs::read_to_string(dir.path().join(SERVE_AUTH_REL)).unwrap();
        assert!(!auth_text.contains(sec.primary_token().unwrap()));
        assert!(!auth_text.contains("argo_ws"));

        // Systemd units use unified vps-sub-meter naming and underscore nftables hook.
        let sb_unit = fs::read_to_string(
            dir.path()
                .join("etc/systemd/system/vps-sub-meter-singbox.service"),
        )
        .unwrap();
        assert!(sb_unit.contains("net.sh apply-hy2 eth0 30000-35000 34443"));
        assert!(sb_unit.contains("ExecStart=/usr/local/lib/vps-sub-meter/bin/sing-box"));
        let xray_unit = fs::read_to_string(
            dir.path()
                .join("etc/systemd/system/vps-sub-meter-xray.service"),
        )
        .unwrap();
        assert!(xray_unit.contains("ExecStart=/usr/local/lib/vps-sub-meter/bin/xray"));
        assert!(xray_unit.contains("XRAY_LOCATION_ASSET=/usr/local/lib/vps-sub-meter/share/xray"));

        let renew_service = fs::read_to_string(
            dir.path()
                .join("etc/systemd/system/vps-sub-meter-cert-renew.service"),
        )
        .unwrap();
        assert!(renew_service.contains("cert.sh auto-renew"));
        let renew_timer = fs::read_to_string(
            dir.path()
                .join("etc/systemd/system/vps-sub-meter-cert-renew.timer"),
        )
        .unwrap();
        assert!(renew_timer.contains("OnCalendar="));
    }

    #[test]
    fn collects_firewall_ports_for_enabled_nodes_and_acme() {
        let cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        let ports = collect_firewall_ports(&cfg);
        assert_eq!(
            ports,
            vec![
                "80/tcp",
                "443/tcp",
                "2053/tcp",
                "2083/tcp",
                "34443/udp",
                "30000:35000/udp",
                "2096/udp",
            ]
        );
    }

    #[test]
    fn excludes_loopback_http_from_public_firewall_ports() {
        let cfg = Config {
            domain: String::new(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        let ports = collect_firewall_ports(&cfg);
        assert_eq!(
            ports,
            vec![
                "443/tcp",
                "2053/tcp",
                "2083/tcp",
                "34443/udp",
                "30000:35000/udp",
                "2096/udp",
            ]
        );
    }

    #[test]
    fn pending_changes_detects_deployment_edits_but_ignores_live_traffic_settings() {
        let dir = tempfile::tempdir().unwrap();
        let mut cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.argo.enabled = true;
        cfg.argo.tunnel_domain = "argo.example.com".into();
        cfg.argo.sub_domain = "argo.example.com".into();
        cfg.save(dir.path()).unwrap();
        crate::test_secrets::fixture(&cfg).save(dir.path()).unwrap();

        assert!(has_pending_changes(dir.path(), &cfg, None));
        apply_all(dir.path()).unwrap();
        let meta = store::current_generation(dir.path()).unwrap().unwrap();
        assert!(meta.config_fingerprint.is_some());
        assert!(!has_pending_changes(dir.path(), &cfg, Some(&meta)));

        // Traffic schedule/quota updates take effect live without `vsm apply`.
        let mut traffic_only = cfg.clone();
        traffic_only.traffic.monthly_gb = 123.0;
        traffic_only.traffic.reset_day = 15;
        assert!(!has_pending_changes(dir.path(), &traffic_only, Some(&meta)));

        // Port, domain, protocol param, preferred IP, or preferred_ips_file edits require apply.
        let mut port_changed = cfg.clone();
        port_changed.nodes.anytls_tcp.port = 24443;
        assert!(has_pending_changes(dir.path(), &port_changed, Some(&meta)));

        let mut domain_changed = cfg.clone();
        domain_changed.domain = "new.example.com".into();
        assert!(has_pending_changes(
            dir.path(),
            &domain_changed,
            Some(&meta)
        ));

        let mut proto_changed = cfg.clone();
        proto_changed.nodes.hysteria2_hop.obfs_salamander =
            !proto_changed.nodes.hysteria2_hop.obfs_salamander;
        assert!(has_pending_changes(dir.path(), &proto_changed, Some(&meta)));

        let mut ip_changed = cfg.clone();
        ip_changed.argo.preferred_ips = Some(vec!["104.16.0.1".parse().unwrap()]);
        assert!(has_pending_changes(dir.path(), &ip_changed, Some(&meta)));

        // Editing the referenced argo-ips.txt file (including country code tags) also flags pending changes.
        let ips_file = dir.path().join("etc/vps-sub-meter/argo-ips.txt");
        fs::create_dir_all(ips_file.parent().unwrap()).unwrap();
        fs::write(&ips_file, "104.16.0.1\n").unwrap();
        assert!(has_pending_changes(dir.path(), &cfg, Some(&meta)));
        let fp_bare = deployment_fingerprint(dir.path(), &cfg);
        fs::write(&ips_file, "104.16.0.1#HK\n").unwrap();
        assert_ne!(deployment_fingerprint(dir.path(), &cfg), fp_bare);
        fs::remove_file(&ips_file).unwrap();
        assert!(!has_pending_changes(dir.path(), &cfg, Some(&meta)));

        // Editing external custom client templates also flags pending changes.
        let custom_mihomo = dir.path().join("etc/vps-sub-meter/templates/mihomo.yaml");
        fs::create_dir_all(custom_mihomo.parent().unwrap()).unwrap();
        fs::write(&custom_mihomo, "mixed-port: 7890\n").unwrap();
        assert!(has_pending_changes(dir.path(), &cfg, Some(&meta)));
        fs::remove_file(&custom_mihomo).unwrap();
        assert!(!has_pending_changes(dir.path(), &cfg, Some(&meta)));

        let custom_sb = dir.path().join("etc/vps-sub-meter/templates/sing-box.json");
        fs::write(&custom_sb, "{}\n").unwrap();
        assert!(has_pending_changes(dir.path(), &cfg, Some(&meta)));
        fs::remove_file(&custom_sb).unwrap();
        assert!(!has_pending_changes(dir.path(), &cfg, Some(&meta)));

        // IP-mode certificate updates change the pinned fingerprint and flag pending changes.
        let mut ip_cfg = Config {
            domain: String::new(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        ip_cfg.nodes.vless_xhttp_pqc.enabled = false;
        ip_cfg.nodes.anytls_tcp.enabled = false;
        ip_cfg.nodes.hysteria2_hop.enabled = false;
        ip_cfg.nodes.tuic_bbr.enabled = false;
        let ip_dir = tempfile::tempdir().unwrap();
        let ip_cert = ip_dir
            .path()
            .join("var/lib/vps-sub-meter/certificates/www.bing.com/fullchain.pem");
        fs::create_dir_all(ip_cert.parent().unwrap()).unwrap();
        fs::write(&ip_cert, "cert-v1").unwrap();
        ip_cfg.save(ip_dir.path()).unwrap();
        crate::test_secrets::fixture(&ip_cfg)
            .save(ip_dir.path())
            .unwrap();
        apply_all(ip_dir.path()).unwrap();
        let ip_meta = store::current_generation(ip_dir.path()).unwrap().unwrap();
        assert!(!has_pending_changes(ip_dir.path(), &ip_cfg, Some(&ip_meta)));
        fs::write(&ip_cert, "cert-v2").unwrap();
        assert!(has_pending_changes(ip_dir.path(), &ip_cfg, Some(&ip_meta)));

        // Legacy current.json without config_fingerprint falls back to node/argo comparison.
        let mut legacy = meta;
        legacy.config_fingerprint = None;
        assert!(!has_pending_changes(dir.path(), &cfg, Some(&legacy)));
        let mut argo_off = cfg.clone();
        argo_off.argo.enabled = false;
        assert!(has_pending_changes(dir.path(), &argo_off, Some(&legacy)));
    }

    #[test]
    fn resolves_legacy_external_and_managed_core_paths_and_supports_singbox_only_without_xray() {
        // 1. Legacy global binary without host-state is reused in systemd units.
        let legacy_dir = tempfile::tempdir().unwrap();
        let legacy_xray = legacy_dir.path().join("usr/local/bin/xray");
        fs::create_dir_all(legacy_xray.parent().unwrap()).unwrap();
        fs::write(&legacy_xray, b"legacy-xray").unwrap();
        let mut cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        assert_eq!(
            host_state::resolve_core_unit_exec_path(legacy_dir.path(), "xray"),
            "/usr/local/bin/xray"
        );
        // External override via host-state takes precedence.
        let mut state = host_state::HostState::default();
        state.cores.xray = Some(host_state::CoreRecord {
            ownership: host_state::CoreOwnership::External,
            bin: Some("/opt/xray/xray".into()),
            asset_dir: Some("/opt/xray/assets".into()),
        });
        state.save(legacy_dir.path()).unwrap();
        write_systemd_units(legacy_dir.path(), &cfg).unwrap();
        let xray_unit = fs::read_to_string(
            legacy_dir
                .path()
                .join("etc/systemd/system/vps-sub-meter-xray.service"),
        )
        .unwrap();
        assert!(xray_unit.contains("ExecStart=/opt/xray/xray"));
        assert!(xray_unit.contains("XRAY_LOCATION_ASSET=/opt/xray/assets"));

        // 2. Sing-box only config applies cleanly with zero xray binary or xray secrets.
        let sb_dir = tempfile::tempdir().unwrap();
        cfg.nodes.vless_reality_pqc.enabled = false;
        cfg.nodes.vless_xhttp_pqc.enabled = false;
        cfg.save(sb_dir.path()).unwrap();
        let rep = apply_all(sb_dir.path()).unwrap();
        assert_eq!(rep.direct_nodes, 3);
        assert_eq!(rep.singbox_nodes, 3);
        assert!(!sb_dir.path().join(XRAY_CONFIG_REL).exists());
        assert!(sb_dir.path().join(SINGBOX_CONFIG_REL).exists());
    }

    #[test]
    fn isolated_subscription_lifecycle_and_key_rotation_respects_revocations() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.nodes.vless_reality_pqc.enabled = false;
        cfg.nodes.vless_xhttp_pqc.enabled = false;
        cfg.argo.enabled = true;
        cfg.argo.tunnel_domain = "tunnel.example.com".into();
        cfg.argo.sub_domain = "argo.example.com".into();
        cfg.save(root).unwrap();
        crate::test_secrets::fixture(&cfg).save(root).unwrap();

        apply_all(root).unwrap();
        edit_subscriptions(root, SubscriptionEdit::Enable).unwrap();
        edit_subscriptions(root, SubscriptionEdit::Add("phone".into())).unwrap();

        let sec = Secrets::load_or_default(root).unwrap();
        assert!(sec.isolated_subscriptions);
        assert_eq!(sec.tokens.len(), 2);
        let default_creds = sec.tokens[0].node_credentials.as_ref().unwrap().clone();
        let phone_creds = sec.tokens[1].node_credentials.as_ref().unwrap().clone();
        assert_ne!(default_creds.id, phone_creds.id);
        assert_ne!(default_creds.reality_uuid, phone_creds.reality_uuid);
        assert_ne!(default_creds.anytls_password, phone_creds.anytls_password);

        // Shared update_tokens path must be blocked once isolated mode is active.
        assert!(update_tokens(root, |_| Ok(())).is_err());

        let auth = store::read_serve_auth(root).unwrap();
        assert!(auth.token_sha256.is_empty());
        let scoped = auth.scoped_tokens.as_ref().unwrap();
        assert_eq!(scoped.len(), 2);

        let meta = store::current_generation(root).unwrap().unwrap();
        assert!(meta.isolated_subscriptions);
        let sub_dir = root
            .join(VAR_DIR)
            .join("generations")
            .join(&meta.id)
            .join("subscriptions");
        assert!(sub_dir.join(&default_creds.id).join("clash.yaml").is_file());
        assert!(
            sub_dir
                .join(&phone_creds.id)
                .join("argo/clash.yaml")
                .is_file()
        );

        let xray_unit =
            fs::read_to_string(root.join("etc/systemd/system/vps-sub-meter-xray.service")).unwrap();
        assert!(xray_unit.contains("RuntimeDirectory=vsm-xray-credential"));
        assert!(xray_unit.contains("token prepare-core xray"));
        assert!(xray_unit.contains("/usr/local/lib/vps-sub-meter/revocable/xray"));

        let sb_unit =
            fs::read_to_string(root.join("etc/systemd/system/vps-sub-meter-singbox.service"))
                .unwrap();
        assert!(
            sb_unit.contains("VSM_CREDENTIAL_SOCKET=/run/vsm-sing-box-credential/control.sock")
        );
        assert!(sb_unit.contains("token prepare-core sing-box"));

        // Rotate subscription link for default; node credentials stay identical.
        let old_link_token = sec.tokens[0].token.clone();
        edit_subscriptions(root, SubscriptionEdit::RotateLink).unwrap();
        let after_link = Secrets::load_or_default(root).unwrap();
        assert_ne!(after_link.tokens[0].token, old_link_token);
        assert_eq!(
            after_link.tokens[0].node_credentials.as_ref().unwrap().id,
            default_creds.id
        );

        // Mark default as pending revocation -> apply_all must refuse until drain completes.
        let rev_path = root.join(VAR_DIR).join("subscription-revocations.json");
        fs::write(
            &rev_path,
            format!(r#"{{"credentials":{{"{}":"pending"}}}}"#, default_creds.id),
        )
        .unwrap();
        assert!(apply_all(root).is_err());

        // Complete revocation -> rotate_node_keys rotates only active "phone", never reviving "default".
        fs::write(
            &rev_path,
            format!(r#"{{"credentials":{{"{}":"complete"}}}}"#, default_creds.id),
        )
        .unwrap();
        rotate_node_keys(root).unwrap();

        let after_rot = Secrets::load_or_default(root).unwrap();
        assert_eq!(
            after_rot.tokens[0].node_credentials.as_ref().unwrap().id,
            default_creds.id
        );
        let new_phone_creds = after_rot.tokens[1].node_credentials.as_ref().unwrap();
        assert_ne!(new_phone_creds.id, phone_creds.id);
        assert_ne!(new_phone_creds.anytls_password, phone_creds.anytls_password);
        assert_ne!(
            new_phone_creds.argo_uuids["argo-vless"],
            phone_creds.argo_uuids["argo-vless"]
        );

        let xray_cfg = fs::read_to_string(root.join(XRAY_CONFIG_REL)).unwrap();
        assert!(!xray_cfg.contains(&default_creds.id));
        assert!(!xray_cfg.contains(&default_creds.argo_uuids["argo-vless"]));
        assert!(xray_cfg.contains(&new_phone_creds.id));
        assert!(xray_cfg.contains(&new_phone_creds.argo_uuids["argo-vless"]));

        let auth_after = store::read_serve_auth(root).unwrap();
        let scoped_after = auth_after.scoped_tokens.unwrap();
        assert_eq!(scoped_after.len(), 1);
        assert_eq!(scoped_after[0].subscription_id, new_phone_creds.id);
    }

    #[test]
    fn disabling_isolation_restores_official_shared_mode_and_rotates_credentials() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mut cfg = Config {
            domain: "sub.example.com".into(),
            public_ip: "203.0.113.10".into(),
            ..crate::config::test_defaults()
        };
        cfg.argo.enabled = true;
        cfg.argo.tunnel_domain = "tunnel.example.com".into();
        cfg.argo.sub_domain = "argo.example.com".into();
        cfg.save(root).unwrap();
        let initial_secrets = crate::test_secrets::fixture(&cfg);
        initial_secrets.save(root).unwrap();

        let shared_reality_uuid = initial_secrets.vless_reality_pqc.uuid.clone();
        let shared_xhttp_uuid = initial_secrets.vless_xhttp_pqc.uuid.clone();
        let shared_anytls_pw = initial_secrets.anytls_tcp.password.clone();
        let shared_hy2_pw = initial_secrets.hysteria2_hop.password.clone();
        let shared_tuic_uuid = initial_secrets.tuic_bbr.uuid.clone();
        let shared_tuic_pw = initial_secrets.tuic_bbr.password.clone();
        let shared_argo_uuid = initial_secrets.argo_ws["argo-vless"].uuid.clone();

        // Disabling before isolation is enabled must fail.
        assert!(edit_subscriptions(root, SubscriptionEdit::Disable).is_err());

        apply_all(root).unwrap();
        edit_subscriptions(root, SubscriptionEdit::Enable).unwrap();
        edit_subscriptions(root, SubscriptionEdit::Add("phone".into())).unwrap();

        let isolated_secrets = Secrets::load_or_default(root).unwrap();
        let default_creds = isolated_secrets.tokens[0]
            .node_credentials
            .as_ref()
            .unwrap()
            .clone();
        let phone_creds = isolated_secrets.tokens[1]
            .node_credentials
            .as_ref()
            .unwrap()
            .clone();

        // Pending revocation must block disabling isolation.
        let rev_path = root.join(VAR_DIR).join("subscription-revocations.json");
        fs::write(
            &rev_path,
            format!(r#"{{"credentials":{{"{}":"pending"}}}}"#, default_creds.id),
        )
        .unwrap();
        assert!(edit_subscriptions(root, SubscriptionEdit::Disable).is_err());

        // Once revocation completes, disabling purges revoked tokens and rotates all shared keys.
        fs::write(
            &rev_path,
            format!(r#"{{"credentials":{{"{}":"complete"}}}}"#, default_creds.id),
        )
        .unwrap();
        edit_subscriptions(root, SubscriptionEdit::Disable).unwrap();

        let after = Secrets::load_or_default(root).unwrap();
        assert!(!after.isolated_subscriptions);
        assert_eq!(after.tokens.len(), 1);
        assert_eq!(after.tokens[0].name, "phone");
        assert!(after.tokens[0].node_credentials.is_none());

        assert_ne!(after.vless_reality_pqc.uuid, shared_reality_uuid);
        assert_ne!(after.vless_reality_pqc.uuid, default_creds.reality_uuid);
        assert_ne!(after.vless_reality_pqc.uuid, phone_creds.reality_uuid);

        assert_ne!(after.vless_xhttp_pqc.uuid, shared_xhttp_uuid);
        assert_ne!(after.vless_xhttp_pqc.uuid, default_creds.xhttp_uuid);
        assert_ne!(after.vless_xhttp_pqc.uuid, phone_creds.xhttp_uuid);

        assert_ne!(after.anytls_tcp.password, shared_anytls_pw);
        assert_ne!(after.anytls_tcp.password, default_creds.anytls_password);
        assert_ne!(after.anytls_tcp.password, phone_creds.anytls_password);

        assert_ne!(after.hysteria2_hop.password, shared_hy2_pw);
        assert_ne!(
            after.hysteria2_hop.password,
            default_creds.hysteria2_password
        );
        assert_ne!(after.hysteria2_hop.password, phone_creds.hysteria2_password);

        assert_ne!(after.tuic_bbr.uuid, shared_tuic_uuid);
        assert_ne!(after.tuic_bbr.uuid, default_creds.tuic_uuid);
        assert_ne!(after.tuic_bbr.uuid, phone_creds.tuic_uuid);

        assert_ne!(after.tuic_bbr.password, shared_tuic_pw);
        assert_ne!(after.tuic_bbr.password, default_creds.tuic_password);
        assert_ne!(after.tuic_bbr.password, phone_creds.tuic_password);

        assert_ne!(after.argo_ws["argo-vless"].uuid, shared_argo_uuid);
        assert_ne!(
            after.argo_ws["argo-vless"].uuid,
            default_creds.argo_uuids["argo-vless"]
        );
        assert_ne!(
            after.argo_ws["argo-vless"].uuid,
            phone_creds.argo_uuids["argo-vless"]
        );

        let xray_unit =
            fs::read_to_string(root.join("etc/systemd/system/vps-sub-meter-xray.service")).unwrap();
        assert!(!xray_unit.contains("/revocable/"));
        assert!(!xray_unit.contains("token prepare-core"));
        assert!(xray_unit.contains("/etc/vps-sub-meter/xray/config.json"));

        let sb_unit =
            fs::read_to_string(root.join("etc/systemd/system/vps-sub-meter-singbox.service"))
                .unwrap();
        assert!(!sb_unit.contains("/revocable/"));
        assert!(!sb_unit.contains("VSM_CREDENTIAL_SOCKET"));
        assert!(!sb_unit.contains("token prepare-core"));
        assert!(sb_unit.contains("/etc/vps-sub-meter/sing-box/config.json"));

        let xray_cfg = fs::read_to_string(root.join(XRAY_CONFIG_REL)).unwrap();
        assert!(!xray_cfg.contains("vsm-credential-api"));
        assert!(!xray_cfg.contains(&default_creds.id));
        assert!(!xray_cfg.contains(&phone_creds.id));
        assert!(xray_cfg.contains(&after.vless_reality_pqc.uuid));
        assert!(xray_cfg.contains(&after.argo_ws["argo-vless"].uuid));

        let auth = store::read_serve_auth(root).unwrap();
        assert!(auth.scoped_tokens.is_none());
        assert_eq!(
            auth.token_sha256,
            vec![store::hash_token(&after.tokens[0].token)]
        );

        let meta = store::current_generation(root).unwrap().unwrap();
        assert!(!meta.isolated_subscriptions);
        let gen_dir = root.join(VAR_DIR).join("generations").join(&meta.id);
        assert!(gen_dir.join("clash.yaml").is_file());
        assert!(gen_dir.join("argo/clash.yaml").is_file());
        assert!(!gen_dir.join("subscriptions").exists());

        // Shared update_tokens works again and repeated disable returns error.
        update_tokens(root, |_| Ok(())).unwrap();
        assert!(edit_subscriptions(root, SubscriptionEdit::Disable).is_err());

        // Re-enabling isolation, revoking the only token, then disabling must mint a fresh default token.
        edit_subscriptions(root, SubscriptionEdit::Enable).unwrap();
        let reisolated = Secrets::load_or_default(root).unwrap();
        let phone_id2 = reisolated.tokens[0]
            .node_credentials
            .as_ref()
            .unwrap()
            .id
            .clone();
        assert_ne!(phone_id2, phone_creds.id);
        fs::write(
            &rev_path,
            format!(
                r#"{{"credentials":{{"{}":"complete","{}":"complete"}}}}"#,
                default_creds.id, phone_id2
            ),
        )
        .unwrap();
        edit_subscriptions(root, SubscriptionEdit::Disable).unwrap();
        let regenerated = Secrets::load_or_default(root).unwrap();
        assert!(!regenerated.isolated_subscriptions);
        assert_eq!(regenerated.tokens.len(), 1);
        assert_eq!(regenerated.tokens[0].name, "default");
        assert!(regenerated.tokens[0].node_credentials.is_none());
    }
}
