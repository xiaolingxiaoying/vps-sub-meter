use std::collections::BTreeSet;
use std::io::{self, Write};
use std::net::{Ipv4Addr, TcpListener, UdpSocket};
use std::path::Path;

use clap::{Args, Subcommand, ValueEnum};
use serde::Serialize;
use serde_json::json;
use vps_sub_meter::render::ARTIFACT_FORMATS;
use vps_sub_meter::{
    apply,
    config::{Config, ConfigError, NodeId, VAR_DIR, check_node_port},
    plan, qr,
    revocation::{self, Core, Revocations, Status as RevocationStatus},
    secrets::{Secrets, SubscriptionToken, random_urlsafe},
    store,
    traffic::TrafficSnapshot,
};

pub fn status_json(
    root: &Path,
    cfg: &Config,
    snap: &TrafficSnapshot,
) -> Result<serde_json::Value, String> {
    let generation = store::current_generation(root).map_err(|e| e.to_string())?;
    let pending_changes = apply::has_pending_changes(root, cfg, generation.as_ref());
    let cert_renewal = cfg
        .manages_acme()
        .then(|| store::read_cert_renew_status_for_domain(root, cfg.tls_sni()))
        .flatten();
    let cert_mode = match cfg.effective_cert_mode() {
        vps_sub_meter::config::EffectiveCertMode::Ip => "ip",
        vps_sub_meter::config::EffectiveCertMode::Acme => "acme",
        vps_sub_meter::config::EffectiveCertMode::External => "external",
    };
    Ok(json!({
        "version": env!("CARGO_PKG_VERSION"),
        "profile_name": cfg.profile_name,
        "argo_profile_name": cfg.argo.profile_name,
        "argo_preferred_ips_file": cfg.argo.preferred_ips_file,
        "address": cfg.primary_host(),
        "https_enabled": cfg.has_tls_domain(),
        "cert_mode": cert_mode,
        "https_port": cfg.server.https_port,
        "interface": snap.interface,
        "traffic": {
            "upload_bytes": snap.upload_bytes,
            "download_bytes": snap.download_bytes,
            "total_used_bytes": snap.total_used(),
            "monthly_limit_bytes": snap.monthly_limit_bytes,
            "next_reset_ts": snap.next_reset_ts,
            "display_tz": cfg.traffic.display_tz,
        },
        "generation": generation,
        "argo_enabled": cfg.argo.enabled,
        "pending_changes": pending_changes,
        "cert_renewal": cert_renewal,
    }))
}

#[derive(Subcommand)]
pub enum ConfigCmd {
    /// 输出当前配置或默认模板的 JSON
    Show {
        #[arg(long)]
        defaults: bool,
        #[arg(long, conflicts_with = "defaults")]
        with_revision: bool,
    },
    /// 输出现有直连节点（JSON）
    Nodes {
        #[arg(long)]
        defaults: bool,
    },
    /// 生成并校验配置预览（JSON）
    Prepare(Box<PrepareArgs>),
    /// 从标准输入读取候选配置 JSON，并保存为 TOML
    Write {
        #[arg(long)]
        replace: bool,
    },
    /// 从标准输入读取候选配置，校验并应用，失败时恢复原配置
    Apply {
        #[arg(long)]
        if_revision: Option<String>,
        #[arg(long, requires = "if_revision", value_name = "FILE")]
        argo_ips_from: Option<std::path::PathBuf>,
        #[arg(long, value_name = "FILE")]
        argo_token_from: Option<std::path::PathBuf>,
        #[arg(long)]
        json: bool,
    },
    /// 校验并更新当前域名的外部证书
    RefreshExternal {
        domain: String,
        #[arg(requires = "key")]
        cert: Option<String>,
        #[arg(requires = "cert")]
        key: Option<String>,
    },
}

#[derive(Args)]
pub struct PrepareArgs {
    #[arg(long)]
    profile_name: Option<String>,
    #[arg(long)]
    argo_profile_name: Option<String>,
    #[arg(long)]
    domain: Option<String>,
    #[arg(long)]
    public_ip: Option<String>,
    #[arg(long)]
    interface: Option<String>,
    #[arg(long)]
    monthly_gib: Option<f64>,
    #[arg(long)]
    reset_day: Option<u8>,
    #[arg(long)]
    ports: Option<Ports>,
    /// 覆盖单个节点端口，可重复指定，例如 anytls_tcp=24443
    #[arg(long = "port", value_parser = parse_node_port, value_name = "节点=端口")]
    node_ports: Vec<(NodeId, u16)>,
    /// 协议预设组合（full 双核五节点 / xray-only / singbox-only）
    #[arg(long, value_enum)]
    preset: Option<Preset>,
    /// 启用指定节点（可重复）
    #[arg(long = "enable-node", value_enum)]
    enable_nodes: Vec<NodeId>,
    /// 停用指定节点（可重复）
    #[arg(long = "disable-node", value_enum)]
    disable_nodes: Vec<NodeId>,
    /// 证书模式（auto / acme / external / ip）
    #[arg(long, value_enum)]
    cert_mode: Option<CertModeArg>,
    /// 订阅 HTTPS 监听端口
    #[arg(long)]
    https_port: Option<u16>,
    /// 外部证书路径（fullchain PEM）
    #[arg(long)]
    external_cert: Option<String>,
    /// 外部私钥路径（privkey PEM）
    #[arg(long)]
    external_key: Option<String>,
    /// REALITY 伪装域名（decoy_sni）
    #[arg(long)]
    decoy_sni: Option<String>,
}

#[derive(Clone, Copy, ValueEnum)]
enum CertModeArg {
    Auto,
    Acme,
    External,
    Ip,
}

impl From<CertModeArg> for vps_sub_meter::config::CertMode {
    fn from(arg: CertModeArg) -> Self {
        match arg {
            CertModeArg::Auto => Self::Auto,
            CertModeArg::Acme => Self::Acme,
            CertModeArg::External => Self::External,
            CertModeArg::Ip => Self::Ip,
        }
    }
}

#[derive(Clone, Copy, ValueEnum)]
enum Preset {
    Full,
    XrayOnly,
    SingboxOnly,
}

#[derive(Clone, ValueEnum)]
enum Ports {
    Keep,
    Defaults,
    Random,
}

fn parse_node_port(value: &str) -> Result<(NodeId, u16), String> {
    let (name, port) = value.split_once('=').ok_or("端口格式应为 节点=端口")?;
    let name = NodeId::from_str(name, false)?;
    let port = port.parse().map_err(|_| "端口必须是 1–65535 之间的整数")?;
    check_node_port(port).map_err(|e| e.to_string())?;
    Ok((name, port))
}

#[derive(Subcommand)]
pub enum TokenCmd {
    /// 列出脱敏后的订阅凭据
    List {
        #[arg(long)]
        json: bool,
    },
    /// 新增订阅凭据
    Add { name: String },
    /// 轮换默认订阅凭据
    Rotate,
    /// 吊销指定名称的订阅凭据
    Revoke {
        name: String,
        /// 同时轮换共享节点凭据并断开所有共享连接（仅共享模式）
        #[arg(long)]
        disconnect_all: bool,
    },
    /// 启用或关闭每订阅独立节点凭据
    Isolate {
        /// 关闭独立节点凭据，切回共享节点凭据与官方内核
        #[arg(long)]
        off: bool,
        #[arg(long)]
        yes: bool,
    },
    /// 查看独立节点凭据的启用状态
    Status,
    #[command(hide = true)]
    PrepareCore {
        #[arg(value_enum)]
        core: Core,
    },
}

#[derive(Args)]
pub struct SubArgs {
    #[arg(long, conflicts_with_all = ["qr", "qr_format", "argo"])]
    json: bool,
    #[arg(long)]
    qr: bool,
    #[arg(long, value_enum)]
    qr_format: Option<QrFormat>,
    #[arg(long)]
    token_name: Option<String>,
    /// 输出 Argo 隧道订阅及其二维码
    #[arg(long)]
    argo: bool,
}

#[derive(Clone, ValueEnum)]
enum QrFormat {
    Universal,
    Clash,
    SingBox,
    Shadowrocket,
}

pub fn config(root: &Path, command: ConfigCmd) -> Result<(), String> {
    match command {
        ConfigCmd::Show {
            defaults,
            with_revision,
        } => {
            if with_revision {
                let (config, base_revision) =
                    Config::load_with_revision(root).map_err(|e| e.to_string())?;
                return print_json(&json!({ "config": config, "base_revision": base_revision }));
            }
            let config = if defaults {
                Config::load_defaults(root)
            } else {
                Config::load(root)
            }
            .map_err(|e| e.to_string())?;
            print_json(&config)
        }
        ConfigCmd::Nodes { defaults } => {
            let config = if defaults {
                Config::load_defaults(root)
            } else {
                Config::load(root)
            }
            .map_err(|e| e.to_string())?;
            print_json(&config.node_views())
        }
        ConfigCmd::Prepare(args) => {
            let args = *args;
            let (mut config, base_revision, fresh) = match Config::load_with_revision(root) {
                Ok((config, revision)) => (config, revision, false),
                Err(ConfigError::Missing(_)) => (
                    Config::load_defaults(root).map_err(|e| e.to_string())?,
                    String::new(),
                    true,
                ),
                Err(error) => return Err(error.to_string()),
            };
            config.profile_name = args.profile_name.unwrap_or(config.profile_name);
            config.argo.profile_name = args.argo_profile_name.unwrap_or(config.argo.profile_name);
            config.domain = args.domain.unwrap_or(config.domain);
            config.public_ip = args.public_ip.unwrap_or(config.public_ip);
            config.interface = args.interface.unwrap_or(config.interface);
            config.traffic.monthly_gb = args.monthly_gib.unwrap_or(config.traffic.monthly_gb);
            config.traffic.reset_day = args.reset_day.unwrap_or(config.traffic.reset_day);
            if let Some(cert_mode) = args.cert_mode {
                config.server.cert_mode = cert_mode.into();
            }
            if let Some(https_port) = args.https_port {
                config.server.https_port = https_port;
            }
            if let Some(cert_path) = args.external_cert {
                let trimmed = cert_path.trim().to_owned();
                config.server.external_cert_path = (!trimmed.is_empty()).then_some(trimmed);
            }
            if let Some(key_path) = args.external_key {
                let trimmed = key_path.trim().to_owned();
                config.server.external_key_path = (!trimmed.is_empty()).then_some(trimmed);
            }
            if let Some(decoy_sni) = args.decoy_sni {
                config.nodes.vless_reality_pqc.decoy_sni = decoy_sni.trim().to_owned();
            }
            if let Some(preset) = args.preset {
                match preset {
                    Preset::Full => {
                        for &node in NodeId::value_variants() {
                            *node.enabled_mut(&mut config) = true;
                        }
                    }
                    Preset::XrayOnly => {
                        config.nodes.vless_reality_pqc.enabled = true;
                        config.nodes.vless_xhttp_pqc.enabled = true;
                        config.nodes.anytls_tcp.enabled = false;
                        config.nodes.hysteria2_hop.enabled = false;
                        config.nodes.tuic_bbr.enabled = false;
                    }
                    Preset::SingboxOnly => {
                        config.nodes.vless_reality_pqc.enabled = false;
                        config.nodes.vless_xhttp_pqc.enabled = false;
                        config.nodes.anytls_tcp.enabled = true;
                        config.nodes.hysteria2_hop.enabled = true;
                        config.nodes.tuic_bbr.enabled = true;
                    }
                }
            }
            for node in args.enable_nodes {
                *node.enabled_mut(&mut config) = true;
            }
            for node in args.disable_nodes {
                *node.enabled_mut(&mut config) = false;
            }
            match args
                .ports
                .unwrap_or(if fresh && args.node_ports.is_empty() {
                    Ports::Random
                } else {
                    Ports::Keep
                }) {
                Ports::Keep => {}
                Ports::Defaults => set_default_node_ports(root, &mut config)?,
                Ports::Random => randomize_node_ports(&mut config, root == Path::new("/"))?,
            }
            for (node, port) in args.node_ports {
                *node.port_mut(&mut config) = port;
            }
            config.validate().map_err(|e| e.to_string())?;
            let deployment_plan =
                plan::build_plan(root, Path::new("/"), &config, root == Path::new("/"))
                    .map_err(|e| e.to_string())?;
            let mode = if config.is_ip_mode() {
                "ip"
            } else if config.xray_fronts_443() {
                "https-shared"
            } else if config.is_external_cert() {
                "https-external"
            } else {
                "https"
            };
            print_json(&json!({
                "config": config,
                "mode": mode,
                "tls_sni": config.tls_sni(),
                "base_revision": base_revision,
                "plan": deployment_plan,
            }))
        }
        ConfigCmd::Write { replace } => {
            let config = read_candidate_config()?;
            config.validate().map_err(|e| e.to_string())?;
            let _lock = store::lock_exclusive(&root.join(VAR_DIR)).map_err(|e| e.to_string())?;
            if !replace {
                match Config::path(root).symlink_metadata() {
                    Ok(_) => return Err("主配置已存在，覆盖时需要 --replace".into()),
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error.to_string()),
                }
            }
            config.save(root).map_err(|e| e.to_string())
        }
        ConfigCmd::Apply {
            if_revision,
            argo_ips_from,
            argo_token_from,
            json,
        } => {
            let config = read_candidate_config()?;
            let ips = argo_ips_from
                .map(std::fs::read_to_string)
                .transpose()
                .map_err(|error| error.to_string())?;
            let token = read_argo_token(argo_token_from.as_deref())?;
            let report = apply::apply_inputs(
                root,
                Some(config),
                if_revision.as_deref(),
                ips.as_deref(),
                token.as_deref(),
            )
            .map_err(|error| error.to_string())?;
            if json {
                return print_json(&report);
            }
            println!(
                "已应用，{}批次 {}",
                if report.generation_changed {
                    "发布"
                } else {
                    "保留"
                },
                report.generation_id
            );
            print_apply_warnings(&report);
            Ok(())
        }
        ConfigCmd::RefreshExternal { domain, cert, key } => {
            let sources = cert.as_deref().zip(key.as_deref());
            let report = apply::refresh_external_certificate(root, &domain, sources)
                .map_err(|e| e.to_string())?;
            println!("已更新外部证书并发布批次 {}", report.generation_id);
            print_apply_warnings(&report);
            Ok(())
        }
    }
}

pub fn read_argo_token(path: Option<&Path>) -> Result<Option<String>, String> {
    use std::io::Read;
    let Some(path) = path else {
        return Ok(None);
    };
    let mut token = String::new();
    std::fs::File::open(path)
        .and_then(|file| file.take(4098).read_to_string(&mut token))
        .map_err(|_| "无法读取 Tunnel Token")?;
    if token.len() > 4097 {
        return Err("Tunnel Token 过长".into());
    }
    Ok(Some(token))
}

pub fn print_apply_warnings(report: &apply::ApplyReport) {
    if let Some(warning) = &report.firewall_warning {
        eprintln!("警告: {warning}");
    }
    if let Some(warning) = &report.argo_warning {
        eprintln!("警告: {warning}");
    }
}

pub fn read_candidate_config() -> Result<Config, String> {
    serde_json::from_reader(io::stdin().lock()).map_err(|e| format!("配置 JSON 无效: {e}"))
}

fn set_default_node_ports(root: &Path, config: &mut Config) -> Result<(), String> {
    let mut defaults = Config::load_defaults(root).map_err(|e| e.to_string())?;
    for &node in NodeId::value_variants() {
        *node.port_mut(config) = *node.port_mut(&mut defaults);
    }
    Ok(())
}

fn randomize_node_ports(cfg: &mut Config, probe_local_ports: bool) -> Result<(), String> {
    const FIRST: u16 = 20_000;
    const COUNT: u16 = 10_000;

    let mut reserved = BTreeSet::from([
        cfg.server.loopback_https_port,
        cfg.server.http_fallback_port,
        cfg.nodes.vless_reality_pqc.loopback_port,
    ]);
    if cfg.manages_acme() {
        reserved.insert(cfg.server.acme_port);
    }
    if cfg.has_tls_domain() && (cfg.is_external_cert() || cfg.server.https_port != 443) {
        reserved.insert(cfg.server.https_port);
    }
    reserved.extend(cfg.server.extra_https_port);
    if cfg.argo.enabled {
        reserved.insert(cfg.argo.loopback_sub_port);
        reserved.extend(cfg.argo.ws_inbounds.iter().map(|ws| ws.port));
    }
    let hop_range = cfg
        .parse_hop_range()
        .map_err(|e| e.to_string())?
        .map(|(start, end)| start..=end);

    let pick_random = |reserved: &mut BTreeSet<u16>, udp: bool| -> Result<u16, String> {
        let mut bytes = [0; 4];
        getrandom::fill(&mut bytes).map_err(|_| "系统随机数不可用".to_owned())?;
        let start = (u32::from_ne_bytes(bytes) % u32::from(COUNT)) as u16;
        let selected = (0..COUNT)
            .map(|offset| FIRST + (start + offset) % COUNT)
            .find(|candidate| {
                if reserved.contains(candidate)
                    || hop_range
                        .as_ref()
                        .is_some_and(|range| range.contains(candidate))
                {
                    return false;
                }
                let addr = (Ipv4Addr::UNSPECIFIED, *candidate);
                !probe_local_ports
                    || if udp {
                        UdpSocket::bind(addr).is_ok()
                    } else {
                        TcpListener::bind(addr).is_ok()
                    }
            })
            .ok_or_else(|| "20000-29999 内没有足够的可用端口".to_owned())?;
        reserved.insert(selected);
        Ok(selected)
    };

    // VLESS + REALITY 优先使用 443（托管域名模式下与订阅 HTTPS 通过 SNI 复用）；外部证书共享主机或 443 不可用时回退随机端口
    let can_use_443 = !cfg.is_external_cert()
        && !reserved.contains(&443)
        && !hop_range.as_ref().is_some_and(|range| range.contains(&443))
        && (!probe_local_ports || TcpListener::bind((Ipv4Addr::UNSPECIFIED, 443)).is_ok());
    if can_use_443 {
        cfg.nodes.vless_reality_pqc.port = 443;
        reserved.insert(443);
    } else {
        reserved.insert(cfg.server.https_port);
        cfg.nodes.vless_reality_pqc.port = pick_random(&mut reserved, false)?;
    }
    reserved.insert(cfg.server.https_port);

    let candidates = cfg.node_views().map(|node| (node.id, node.transport));
    for (id, transport) in candidates {
        if id != NodeId::VlessRealityPqc {
            *id.port_mut(cfg) = pick_random(
                &mut reserved,
                transport == vps_sub_meter::config::Transport::Udp,
            )?;
        }
    }
    Ok(())
}

fn token_list_entries(root: &Path) -> Result<serde_json::Value, String> {
    let secrets = Secrets::load_or_default(root).map_err(|e| e.to_string())?;
    let revocations = subscription_revocations(root, &secrets)?;
    let mut can_be_default = true;
    let entries: Vec<_> = secrets
        .tokens
        .iter()
        .map(|token| {
            let status = token
                .node_credentials
                .as_ref()
                .and_then(|identity| revocations.status(&identity.id));
            let is_default = status.is_none() && can_be_default;
            can_be_default &= !is_default;
            TokenSummary {
                name: &token.name,
                created_at: token.created_at,
                masked: mask_token(&token.token),
                default: is_default,
                status: match status {
                    Some(RevocationStatus::Pending) => "pending",
                    Some(RevocationStatus::Complete) => "revoked",
                    None => "active",
                },
            }
        })
        .collect();
    serde_json::to_value(entries).map_err(|e| e.to_string())
}

fn subscription_revocations(root: &Path, secrets: &Secrets) -> Result<Revocations, String> {
    if secrets.isolated_subscriptions {
        Revocations::load(root).map_err(|e| e.to_string())
    } else {
        Ok(Revocations::default())
    }
}

fn token_mutate(root: &Path, command: TokenCmd) -> Result<(), String> {
    apply::update_tokens(root, |tokens| {
        match command {
            TokenCmd::Add { name } => {
                let name = name.trim();
                if name.is_empty() || name.chars().any(char::is_control) {
                    return Err("凭据名称无效".into());
                }
                if tokens.iter().any(|token| token.name == name) {
                    return Err("凭据名称已存在".into());
                }
                tokens.push(SubscriptionToken {
                    name: name.to_owned(),
                    token: random_urlsafe(32).map_err(|e| e.to_string())?,
                    created_at: chrono::Utc::now().timestamp(),
                    node_credentials: None,
                });
            }
            TokenCmd::Rotate => {
                let first = tokens.first_mut().ok_or("尚未生成默认凭据")?;
                first.token = random_urlsafe(32).map_err(|e| e.to_string())?;
                first.created_at = chrono::Utc::now().timestamp();
            }
            TokenCmd::Revoke { name, .. } => {
                apply::remove_shared_token(tokens, &name).map_err(|e| e.to_string())?;
            }
            _ => unreachable!(),
        }
        Ok(())
    })
    .map_err(|e| e.to_string())
}

pub fn sub(root: &Path, args: SubArgs) -> Result<(), String> {
    let config = match store::applied_config(root).map_err(|error| error.to_string())? {
        Some(config) => config,
        None => Config::load(root).map_err(|error| error.to_string())?,
    };
    let secrets = Secrets::load_or_default(root).map_err(|e| e.to_string())?;
    let revocations = subscription_revocations(root, &secrets)?;
    let generation = store::current_generation(root).ok().flatten();
    let is_active = |token: &SubscriptionToken| {
        token
            .node_credentials
            .as_ref()
            .is_none_or(|identity| revocations.status(&identity.id).is_none())
    };
    let selected = match args.token_name {
        Some(name) => {
            &secrets.tokens
                [apply::unique_token_index(&secrets.tokens, &name).map_err(|e| e.to_string())?]
        }
        None => secrets
            .tokens
            .iter()
            .find(|token| is_active(token))
            .ok_or("尚未生成订阅凭据")?,
    };
    if !is_active(selected) {
        return Err("该订阅凭据已停用".into());
    }
    let token = &selected.token;
    let legacy = store::PublishedSubscription::from_config(&config);
    let subscription = generation
        .as_ref()
        .and_then(|generation| generation.subscription.as_ref())
        .unwrap_or(&legacy);
    let direct_base = subscription.direct.url(token);
    if args.json {
        let argo = subscription.argo.as_ref().map(|profile| {
            subscription_links(&profile.url(token), &config, generation.as_ref(), true)
        });
        return print_json(&json!({
            "direct": subscription_links(&direct_base, &config, generation.as_ref(), false),
            "argo": argo,
        }));
    }

    let (base, profile_name) = if args.argo {
        let profile = subscription.argo.as_ref().ok_or("Argo 隧道订阅尚未启用")?;
        (profile.url(token), &profile.title)
    } else {
        (direct_base, &subscription.direct.title)
    };
    if !args.argo && config.is_ip_mode() {
        eprintln!("提示：此订阅仅限本机，可通过 SSH 转发访问。远程订阅可使用 Argo 或域名 HTTPS。");
    }
    println!("订阅名称:     {profile_name}");
    println!("通用订阅:     {base} (自动识别 Clash/sing-box/Shadowrocket/浏览器)");
    println!("看板:         {base}/index");
    let links = subscription_links(&base, &config, generation.as_ref(), args.argo);
    for format in ARTIFACT_FORMATS {
        if let Some(url) = links[format.id].as_str() {
            println!("{:<14} {url}", format!("{}:", format.label));
        }
    }
    if let Some(format) = args.qr_format.or(args.qr.then_some(QrFormat::Clash)) {
        match format {
            QrFormat::Universal => {
                print!("{}", qr::render_ansi(&base)?);
            }
            QrFormat::Clash | QrFormat::SingBox | QrFormat::Shadowrocket => {
                let id = match format {
                    QrFormat::Clash => "clash",
                    QrFormat::SingBox => "sing_box",
                    QrFormat::Shadowrocket => "shadowrocket",
                    QrFormat::Universal => unreachable!(),
                };
                let format = ARTIFACT_FORMATS
                    .iter()
                    .find(|format| format.id == id)
                    .unwrap();
                let url = links[id]
                    .as_str()
                    .ok_or("当前未启用 sing-box 兼容节点，无 sing-box 订阅链接")?;
                print!(
                    "{}",
                    qr::render_ansi(&format.qr_payload(url, profile_name, false))?
                );
            }
        }
    }
    Ok(())
}

fn subscription_links(
    base: &str,
    cfg: &Config,
    generation: Option<&store::GenerationMeta>,
    argo: bool,
) -> serde_json::Value {
    let mut links = serde_json::Map::new();
    links.insert("universal".into(), json!(base));
    links.insert("index".into(), json!(format!("{base}/index")));
    for format in ARTIFACT_FORMATS {
        let available = generation.map_or_else(
            || match format.id {
                "sing_box" if argo => cfg.argo.enabled && !cfg.argo.ws_inbounds.is_empty(),
                "sing_box" => cfg
                    .node_views()
                    .iter()
                    .any(|node| node.enabled && node.sing_box_compatible),
                "shadowrocket" | "uri" if !argo && cfg.is_ip_mode() => {
                    cfg.nodes.vless_reality_pqc.enabled
                        || cfg.nodes.vless_xhttp_pqc.enabled
                        || cfg.nodes.hysteria2_hop.enabled
                }
                "clash" | "shadowrocket" | "uri" => true,
                _ => false,
            },
            |generation| format.is_published(generation, argo),
        );
        if available {
            links.insert(format.id.into(), json!(format.url(base)));
        }
    }
    serde_json::Value::Object(links)
}

pub fn token(root: &Path, command: TokenCmd) -> Result<(), String> {
    if let TokenCmd::PrepareCore { core } = command {
        return core.prepare(root).map_err(|e| e.to_string());
    }
    if let TokenCmd::List { json } = command {
        let entries = token_list_entries(root)?;
        if json {
            return print_json(&entries);
        }
        for entry in entries.as_array().expect("token entries are an array") {
            let suffix = if entry["default"] == true {
                "（默认）"
            } else {
                ""
            };
            println!(
                "{} {}{suffix} [{}]",
                entry["name"].as_str().unwrap_or_default(),
                entry["masked"].as_str().unwrap_or_default(),
                entry["status"].as_str().unwrap_or_default()
            );
        }
        return Ok(());
    }

    let secrets = Secrets::load_or_default(root).map_err(|e| e.to_string())?;
    if matches!(command, TokenCmd::Status) {
        let applied = store::applied_config(root).map_err(|e| e.to_string())?;
        let config = match applied.clone() {
            Some(config) => config,
            None => Config::load(root).map_err(|e| e.to_string())?,
        };
        let revocations = subscription_revocations(root, &secrets)?;
        return print_json(&json!({
            "isolated": secrets.isolated_subscriptions,
            "supported": revocation::supported(&config),
            "cores_installed": (!config.any_xray_enabled() || Core::Xray.binary(root).is_file())
                && (!config.any_singbox_enabled() || Core::SingBox.binary(root).is_file()),
            "official_cores_installed": (!config.any_xray_enabled()
                || vps_sub_meter::host_state::resolve_core_binary(root, "xray").is_some())
                && (!config.any_singbox_enabled()
                    || vps_sub_meter::host_state::resolve_core_binary(root, "sing-box").is_some()),
            "applied": applied.is_some(),
            "pending_revocations": revocations.has_pending(),
        }));
    }

    if let TokenCmd::Isolate { off, yes } = command {
        if off {
            if !yes {
                return Err("切回共享节点凭据并轮换节点身份前，请确认维护窗口后使用 --yes".into());
            }
            apply::edit_subscriptions(root, apply::SubscriptionEdit::Disable)
                .map_err(|e| e.to_string())?;
            println!("已关闭独立节点凭据并切回官方内核，请刷新已导入的订阅");
            return Ok(());
        }
        if !yes {
            return Err("首次切换会替换旧节点身份，请确认维护窗口后使用 --yes".into());
        }
        apply::edit_subscriptions(root, apply::SubscriptionEdit::Enable)
            .map_err(|e| e.to_string())?;
        println!("已启用独立节点凭据，请刷新已导入的订阅");
        return Ok(());
    }

    if secrets.isolated_subscriptions {
        match command {
            TokenCmd::Revoke {
                name,
                disconnect_all,
            } => {
                if disconnect_all {
                    return Err("独立节点凭据模式不支持 --disconnect-all，请使用普通吊销".into());
                }
                revocation::revoke(root, &name)?;
                println!("已吊销订阅，相关节点凭据和连接已撤销");
            }
            TokenCmd::Add { name } => {
                apply::edit_subscriptions(root, apply::SubscriptionEdit::Add(name))
                    .map_err(|e| e.to_string())?;
                println!("已新增独立订阅凭据");
            }
            TokenCmd::Rotate => {
                apply::edit_subscriptions(root, apply::SubscriptionEdit::RotateLink)
                    .map_err(|e| e.to_string())?;
                println!("已轮换默认订阅链接");
            }
            _ => unreachable!(),
        }
        return Ok(());
    }

    match command {
        TokenCmd::Revoke {
            name,
            disconnect_all: true,
        } => {
            apply::edit_subscriptions(root, apply::SubscriptionEdit::RevokeShared(name.clone()))
                .map_err(|e| e.to_string())?;
            println!("已吊销 {name}，旧共享节点均已失效，其余订阅请刷新");
        }
        command => {
            let link_only = matches!(command, TokenCmd::Revoke { .. });
            token_mutate(root, command)?;
            println!("订阅凭据已更新");
            if link_only {
                eprintln!("仅停用订阅下载，已导入的旧节点仍可使用");
            }
        }
    }
    Ok(())
}

#[derive(Serialize)]
struct TokenSummary<'a> {
    name: &'a str,
    created_at: i64,
    masked: String,
    default: bool,
    status: &'static str,
}

fn mask_token(token: &str) -> String {
    let chars: Vec<char> = token.chars().collect();
    if chars.len() <= 8 {
        return "***".into();
    }
    let first: String = chars[..4].iter().collect();
    let last: String = chars[chars.len() - 4..].iter().collect();
    format!("{first}...{last}")
}

pub fn print_json(value: &impl Serialize) -> Result<(), String> {
    let mut stdout = io::stdout().lock();
    serde_json::to_writer(&mut stdout, value).map_err(|e| e.to_string())?;
    writeln!(stdout).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn random_node_ports_are_distinct_and_avoid_configured_listeners() {
        let mut cfg: Config =
            toml::from_str(include_str!("../templates/default-config.toml")).unwrap();
        cfg.domain = "sub.example.com".into();
        cfg.server.extra_https_port = Some(20_001);
        cfg.nodes.hysteria2_hop.hop_range = Some("20002-29990".into());
        randomize_node_ports(&mut cfg, false).unwrap();

        assert_eq!(cfg.nodes.vless_reality_pqc.port, 443);
        let others = BTreeSet::from([
            cfg.nodes.vless_xhttp_pqc.port,
            cfg.nodes.anytls_tcp.port,
            cfg.nodes.hysteria2_hop.port,
            cfg.nodes.tuic_bbr.port,
        ]);
        assert_eq!(others.len(), 4);
        assert!(others.iter().all(|p| (20_000..=29_999).contains(p)));
        assert!(!others.contains(&20_001));
        assert!(others.iter().all(|p| !(20_002..=29_990).contains(p)));

        // 当 443 已被其他配置占用时，REALITY 自动回退到 20000-29999 随机端口
        cfg.server.extra_https_port = Some(443);
        randomize_node_ports(&mut cfg, false).unwrap();
        assert!((20_000..=29_999).contains(&cfg.nodes.vless_reality_pqc.port));
    }
}
