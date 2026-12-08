//! Pure dual-core server and multi-format client subscription compiler.

pub mod client;
pub mod server;

pub(crate) fn compile_argo_ingress(
    config: &Config,
    secrets: &Secrets,
    paths: &CertPaths,
) -> Result<Vec<u8>, CompileError> {
    use serde_json::json;
    let mut ingress = vec![json!({
        "hostname": config.argo.sub_domain.trim().to_ascii_lowercase(),
        "path": "^/sub(/|$)",
        "service": format!("http://127.0.0.1:{}", config.argo.loopback_sub_port)
    })];
    for ws in &config.argo.ws_inbounds {
        let secret = secrets
            .argo_ws
            .get(&ws.id)
            .ok_or_else(|| CompileError::Format("缺少 Argo WS 路径".into()))?;
        let path = secret.path.split('?').next().unwrap_or_default();
        if !path.starts_with('/') {
            return Err(CompileError::Format("Argo WS 路径必须以 / 开头".into()));
        }
        let mut pattern = String::from("^");
        for ch in path.chars() {
            if r"\.^$|?*+()[]{}".contains(ch) {
                pattern.push('\\');
            }
            pattern.push(ch);
        }
        pattern.push('$');
        let host = match ws.listen.as_str() {
            "0.0.0.0" => "127.0.0.1".into(),
            "::" => "[::1]".into(),
            host if host.contains(':') => format!("[{host}]"),
            host => host.to_owned(),
        };
        let scheme = if ws.tls { "https" } else { "http" };
        let mut rule = json!({
            "hostname": config.argo.tunnel_domain.trim().to_ascii_lowercase(),
            "path": pattern,
            "service": format!("{scheme}://{host}:{}", ws.port)
        });
        if ws.tls {
            rule["originRequest"] =
                json!({ "originServerName": config.tls_sni(), "caPool": paths.fullchain });
        }
        ingress.push(rule);
    }
    ingress.push(json!({ "service": "http_status:404" }));
    serde_json::to_vec_pretty(&json!({ "ingress": ingress }))
        .map_err(|error| CompileError::Format(error.to_string()))
}

use std::path::{Path, PathBuf};

use crate::config::Config;
use crate::secrets::{Secrets, SubscriptionNodeCredentials};

#[derive(Debug, thiserror::Error)]
pub enum CompileError {
    #[error("配置校验失败: {0}")]
    Config(#[from] crate::config::ConfigError),
    #[error("读取模板文件失败: {0}")]
    Io(#[from] std::io::Error),
    #[error("模板格式错误: {0}")]
    Format(String),
    #[error("无法为 IP 模式固定 TLS 证书 {path}: {reason}")]
    TlsCertificate { path: String, reason: String },
}

#[derive(Clone, Debug)]
pub struct ClientBundle {
    pub clash_yaml: String,
    pub sing_box_json: Option<String>,
    pub shadowrocket_txt: String,
    pub uri_txt: String,
    pub direct_node_names: Vec<String>,
    pub singbox_node_names: Vec<String>,
}

pub struct ArtifactFormat {
    pub id: &'static str,
    pub label: &'static str,
    pub filename: &'static str,
    pub mime: &'static str,
    pub attachment_ext: Option<&'static str>,
    pub qr_route: &'static str,
    content: fn(&ClientBundle) -> Option<&str>,
}

pub static ARTIFACT_FORMATS: &[ArtifactFormat] = &[
    ArtifactFormat {
        id: "clash",
        label: "Clash/Mihomo",
        filename: "clash.yaml",
        mime: "text/yaml; charset=utf-8",
        attachment_ext: Some("yaml"),
        qr_route: "qr/clash.svg",
        content: |bundle| Some(&bundle.clash_yaml),
    },
    ArtifactFormat {
        id: "sing_box",
        label: "sing-box",
        filename: "sing-box.json",
        mime: "application/json; charset=utf-8",
        attachment_ext: Some("json"),
        qr_route: "qr/sing-box.svg",
        content: |bundle| bundle.sing_box_json.as_deref(),
    },
    ArtifactFormat {
        id: "shadowrocket",
        label: "Shadowrocket",
        filename: "shadowrocket.txt",
        mime: "text/plain; charset=utf-8",
        attachment_ext: Some("txt"),
        qr_route: "qr/shadowrocket.svg",
        content: |bundle| (!bundle.shadowrocket_txt.is_empty()).then_some(&bundle.shadowrocket_txt),
    },
    ArtifactFormat {
        id: "uri",
        label: "URI",
        filename: "uri.txt",
        mime: "text/plain; charset=utf-8",
        attachment_ext: None,
        qr_route: "qr/uri.svg",
        content: |bundle| (!bundle.uri_txt.is_empty()).then_some(&bundle.uri_txt),
    },
    #[cfg(test)]
    ArtifactFormat {
        id: "fixture",
        label: "Fixture",
        filename: "fixture.txt",
        mime: "text/plain; charset=utf-8",
        attachment_ext: None,
        qr_route: "qr/fixture.svg",
        content: |_| Some("fixture content"),
    },
];

impl ArtifactFormat {
    pub fn is_published(&self, generation: &crate::store::GenerationMeta, argo: bool) -> bool {
        match (self.id, argo) {
            ("sing_box", false) => !generation.singbox_nodes.is_empty(),
            ("sing_box", true) => generation
                .argo_files
                .iter()
                .any(|file| file == self.filename),
            ("clash", _) => true,
            (_, true) => generation
                .argo_files
                .iter()
                .any(|file| file == self.filename),
            (_, false) => generation.files.iter().any(|file| file == self.filename),
        }
    }

    pub fn url(&self, base: &str) -> String {
        format!("{base}/{}", self.filename)
    }

    pub fn qr_payload(&self, url: &str, profile: &str, client_import: bool) -> String {
        use crate::config::pct;
        use base64::{Engine, engine::general_purpose::STANDARD};

        match self.id {
            "sing_box" => format!(
                "sing-box://import-remote-profile?url={}#{}",
                pct(url),
                pct(profile)
            ),
            "shadowrocket" if client_import => {
                format!("sub://{}#{}", STANDARD.encode(url.as_bytes()), pct(profile))
            }
            _ => url.to_owned(),
        }
    }
}

impl ClientBundle {
    pub fn artifacts(&self) -> impl Iterator<Item = (&'static ArtifactFormat, &str)> {
        ARTIFACT_FORMATS
            .iter()
            .filter_map(|format| (format.content)(self).map(|body| (format, body)))
    }
}

#[derive(Clone, Debug)]
pub struct CompiledDeployment {
    pub xray_server: Option<String>,
    pub singbox_server: Option<String>,
    pub clients: ClientBundle,
    pub argo_clients: Option<ClientBundle>,
}

#[derive(Clone, Debug)]
pub struct CertPaths {
    pub fullchain: String,
    pub privkey: String,
}

pub fn cert_paths(root: &Path, config: &Config) -> CertPaths {
    cert_paths_for_target(root, config)
}

pub fn cert_paths_for_target(target_root: &Path, config: &Config) -> CertPaths {
    let base = if target_root == Path::new("/") {
        PathBuf::from("/var/lib/vps-sub-meter/certificates")
    } else {
        target_root.join("var/lib/vps-sub-meter/certificates")
    };
    if config.is_external_cert() {
        external_cert_paths(&base, config.tls_sni())
    } else {
        CertPaths::in_dir(&base.join(config.tls_sni()))
    }
}

pub(crate) fn external_cert_paths(base: &Path, domain: &str) -> CertPaths {
    CertPaths::in_dir(&base.join(".external").join(domain))
}

impl CertPaths {
    fn in_dir(dir: &Path) -> Self {
        Self {
            fullchain: dir.join("fullchain.pem").to_string_lossy().into_owned(),
            privkey: dir.join("privkey.pem").to_string_lossy().into_owned(),
        }
    }
}
pub fn compile_all(
    root: &Path,
    config: &Config,
    secrets: &Secrets,
) -> Result<CompiledDeployment, CompileError> {
    compile_all_for_target(root, root, config, secrets)
}

/// Render both entry points from the same subscription-specific identities.
pub fn compile_subscription_clients(
    root: &Path,
    config: &Config,
    secrets: &Secrets,
    credentials: &SubscriptionNodeCredentials,
) -> Result<(ClientBundle, Option<ClientBundle>), CompileError> {
    let templates = client::ClientTemplates::load(root);
    let preferred = config
        .argo
        .enabled
        .then(|| client::load_argo_preferred_entries(root, config));
    compile_subscription_clients_with_templates(
        root,
        config,
        secrets,
        credentials,
        preferred.as_deref(),
        &templates,
    )
}

pub(crate) fn compile_subscription_clients_with_templates(
    root: &Path,
    config: &Config,
    secrets: &Secrets,
    credentials: &SubscriptionNodeCredentials,
    preferred: Option<&[client::ArgoPreferredEntry]>,
    templates: &client::ClientTemplates,
) -> Result<(ClientBundle, Option<ClientBundle>), CompileError> {
    let mut scoped = secrets.clone();
    scoped.tokens.clear();
    scoped
        .vless_reality_pqc
        .uuid
        .clone_from(&credentials.reality_uuid);
    scoped
        .vless_xhttp_pqc
        .uuid
        .clone_from(&credentials.xhttp_uuid);
    scoped
        .anytls_tcp
        .password
        .clone_from(&credentials.anytls_password);
    scoped
        .hysteria2_hop
        .password
        .clone_from(&credentials.hysteria2_password);
    scoped.tuic_bbr.uuid.clone_from(&credentials.tuic_uuid);
    scoped
        .tuic_bbr
        .password
        .clone_from(&credentials.tuic_password);
    if config.argo.enabled {
        for ws in &config.argo.ws_inbounds {
            let secret = scoped
                .argo_ws
                .get_mut(&ws.id)
                .ok_or_else(|| server::missing_argo_transport(ws))?;
            secret.uuid = server::argo_uuid(credentials, ws)?.to_owned();
        }
    }

    let direct = client::compile_direct_with_templates(root, config, &scoped, templates)?;
    let argo = preferred
        .map(|entries| {
            client::compile_argo_clients_with_entries(config, &scoped, entries.to_vec(), templates)
        })
        .transpose()?;
    Ok((direct, argo))
}

/// Build both core configurations with only the explicitly supplied identities.
pub fn compile_subscription_servers(
    config: &Config,
    secrets: &Secrets,
    certs: &CertPaths,
    subscriptions: &[SubscriptionNodeCredentials],
) -> Result<(Option<String>, Option<String>), CompileError> {
    config.validate()?;
    Ok((
        server::compile_xray_server_with_users(config, secrets, certs, Some(subscriptions))?,
        server::compile_singbox_server_with_users(config, secrets, certs, Some(subscriptions))?,
    ))
}

pub fn compile_all_for_target(
    source_root: &Path,
    target_root: &Path,
    config: &Config,
    secrets: &Secrets,
) -> Result<CompiledDeployment, CompileError> {
    let preferred = config
        .argo
        .enabled
        .then(|| client::load_argo_preferred_entries(source_root, config));
    let templates = client::ClientTemplates::load(source_root);
    compile_deployment(
        source_root,
        target_root,
        config,
        secrets,
        preferred,
        &templates,
    )
}

pub(crate) fn compile_deployment(
    source_root: &Path,
    target_root: &Path,
    config: &Config,
    secrets: &Secrets,
    preferred: Option<Vec<client::ArgoPreferredEntry>>,
    templates: &client::ClientTemplates,
) -> Result<CompiledDeployment, CompileError> {
    config.validate()?;
    let certs = cert_paths_for_target(target_root, config);
    let xray_server = server::compile_xray_server(config, secrets, &certs)?;
    let singbox_server = server::compile_singbox_server(config, secrets, &certs)?;
    let clients = client::compile_direct_with_templates(source_root, config, secrets, templates)?;
    let argo_clients = preferred
        .map(|entries| {
            client::compile_argo_clients_with_entries(config, secrets, entries, templates)
        })
        .transpose()?;
    Ok(CompiledDeployment {
        xray_server,
        singbox_server,
        clients,
        argo_clients,
    })
}
