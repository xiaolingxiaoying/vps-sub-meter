//! Debian and Ubuntu operations used by the deployment transaction.

use std::fs;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

use crate::apply::{ARGO_SERVICE, ApplyError, Hy2RuleSpec, fix_live_permissions};
use crate::config::{Config, ListenerSpec};
use crate::render;
use crate::serve::{SERVE_READY_REL, ServeReady};
use crate::store;

pub trait HostOps {
    fn is_live(&self) -> bool;
    fn manage_in_sandbox(&self) -> bool {
        false
    }
    fn systemctl(&self, args: &[&str]) -> Result<(), ApplyError>;
    fn is_active(&self, unit: &str) -> bool;
    fn is_enabled(&self, unit: &str) -> bool;
    fn unit_exists(&self, root: &Path, unit: &str) -> bool;
    fn main_pid(&self, unit: &str) -> Option<u32>;
    fn serve_binary_is_current(&self, _pid: u32) -> bool {
        true
    }
    fn core_binary_is_current(&self, _pid: u32, _binary: &Path) -> bool {
        true
    }
    fn apply_hy2(&self, spec: &Hy2RuleSpec) -> Result<(), ApplyError>;
    fn cleanup_hy2(&self) -> Result<(), ApplyError>;
    fn hy2_rule_matches(&self, expected: Option<&Hy2RuleSpec>) -> bool;
    fn snapshot_hy2(&self) -> Result<Option<String>, ApplyError> {
        Ok(None)
    }
    fn restore_hy2(
        &self,
        expected: Option<&Hy2RuleSpec>,
        _saved: Option<&str>,
    ) -> Result<(), ApplyError> {
        if self.hy2_rule_matches(expected) {
            return Ok(());
        }
        match expected {
            Some(spec) => self.apply_hy2(spec),
            None => self.cleanup_hy2(),
        }
    }
    fn sync_ufw(&self, specs: &[String]) -> Option<String>;
    fn prepare_argo(&self, _ingress: &[u8]) -> Result<String, ApplyError> {
        Ok("/usr/local/lib/vps-sub-meter/bin/cloudflared".into())
    }
    fn verify_argo_ready(&self) -> Result<(), ApplyError> {
        self.verify_unit_active(ARGO_SERVICE)
    }
    fn fix_permissions(&self, gen_dir: &Path);
    fn sync_external_cert(
        &self,
        _sni: &str,
        _cert_path: &str,
        _key_path: &str,
        _cert_base: &Path,
    ) -> Result<(), ApplyError> {
        Ok(())
    }
    fn verify_serve_ready(
        &self,
        root: &Path,
        config: &Config,
        old_pid: Option<u32>,
        restarted: bool,
    ) -> Result<(), ApplyError>;
    fn verify_unit_active(&self, unit: &str) -> Result<(), ApplyError>;
    fn verify_core_ready(&self, unit: &str, _listeners: &[ListenerSpec]) -> Result<(), ApplyError> {
        self.verify_unit_active(unit)
    }
}

pub struct LiveHostOps;

impl HostOps for LiveHostOps {
    fn is_live(&self) -> bool {
        true
    }

    fn systemctl(&self, args: &[&str]) -> Result<(), ApplyError> {
        let status = Command::new("systemctl").args(args).status()?;
        if status.success() {
            Ok(())
        } else {
            Err(ApplyError::System(format!(
                "systemctl {} 失败",
                args.join(" ")
            )))
        }
    }

    fn is_active(&self, unit: &str) -> bool {
        Command::new("systemctl")
            .args(["is-active", "--quiet", unit])
            .status()
            .is_ok_and(|s| s.success())
    }

    fn is_enabled(&self, unit: &str) -> bool {
        Command::new("systemctl")
            .args(["is-enabled", "--quiet", unit])
            .status()
            .is_ok_and(|s| s.success())
    }

    fn unit_exists(&self, root: &Path, unit: &str) -> bool {
        root.join("etc/systemd/system").join(unit).exists()
    }

    fn main_pid(&self, unit: &str) -> Option<u32> {
        let out = Command::new("systemctl")
            .args(["show", "-p", "MainPID", "--value", unit])
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        String::from_utf8_lossy(&out.stdout)
            .trim()
            .parse::<u32>()
            .ok()
            .filter(|&pid| pid > 0)
    }

    #[cfg(target_os = "linux")]
    fn serve_binary_is_current(&self, pid: u32) -> bool {
        self.core_binary_is_current(pid, Path::new("/usr/local/bin/vps-sub-meter"))
    }

    #[cfg(target_os = "linux")]
    fn core_binary_is_current(&self, pid: u32, binary: &Path) -> bool {
        use std::os::unix::fs::MetadataExt;

        match (
            fs::metadata(format!("/proc/{pid}/exe")),
            fs::metadata(binary),
        ) {
            (Ok(running), Ok(installed)) => {
                (running.dev(), running.ino()) == (installed.dev(), installed.ino())
            }
            _ => false,
        }
    }

    fn apply_hy2(&self, spec: &Hy2RuleSpec) -> Result<(), ApplyError> {
        let helper = Path::new("/usr/local/lib/vps-sub-meter/net.sh");
        if !helper.is_file() {
            return Err(ApplyError::System(
                "找不到 /usr/local/lib/vps-sub-meter/net.sh".into(),
            ));
        }
        let out = Command::new(helper)
            .args([
                "apply-hy2",
                &spec.interface,
                &spec.range,
                &spec.target_port.to_string(),
            ])
            .output()?;
        if out.status.success() {
            Ok(())
        } else {
            Err(ApplyError::System(format!(
                "Hy2 nftables 规则应用失败: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            )))
        }
    }

    fn cleanup_hy2(&self) -> Result<(), ApplyError> {
        let helper = Path::new("/usr/local/lib/vps-sub-meter/net.sh");
        if !helper.is_file() {
            return Ok(());
        }
        let out = Command::new(helper).arg("cleanup-hy2").output()?;
        if out.status.success() {
            Ok(())
        } else {
            Err(ApplyError::System(format!(
                "Hy2 nftables 规则清理失败: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            )))
        }
    }

    fn hy2_rule_matches(&self, expected: Option<&Hy2RuleSpec>) -> bool {
        let Ok(out) = Command::new("nft")
            .args(["list", "table", "inet", "vps_sub_meter_hy2"])
            .output()
        else {
            return expected.is_none();
        };
        match expected {
            None => !out.status.success(),
            Some(spec) => {
                if !out.status.success() {
                    return false;
                }
                let text = String::from_utf8_lossy(&out.stdout);
                text.contains(&spec.interface)
                    && text.contains(&spec.range)
                    && text.contains(&spec.target_port.to_string())
            }
        }
    }

    fn snapshot_hy2(&self) -> Result<Option<String>, ApplyError> {
        let tables = Command::new("nft").args(["list", "tables"]).output()?;
        if !tables.status.success() {
            return Err(ApplyError::System("无法读取 nftables 表清单".into()));
        }
        if !String::from_utf8_lossy(&tables.stdout)
            .lines()
            .any(|line| line.trim() == "table inet vps_sub_meter_hy2")
        {
            return Ok(None);
        }
        let table = Command::new("nft")
            .args(["list", "table", "inet", "vps_sub_meter_hy2"])
            .output()?;
        if !table.status.success() {
            return Err(ApplyError::System("无法备份项目 Hy2 规则".into()));
        }
        String::from_utf8(table.stdout)
            .map(Some)
            .map_err(|error| ApplyError::System(error.to_string()))
    }

    fn restore_hy2(
        &self,
        _expected: Option<&Hy2RuleSpec>,
        saved: Option<&str>,
    ) -> Result<(), ApplyError> {
        use std::io::Write;
        use std::process::Stdio;
        let current = self.snapshot_hy2()?;
        if current.as_deref() == saved {
            return Ok(());
        }
        let mut command = String::new();
        if current.is_some() {
            command.push_str("delete table inet vps_sub_meter_hy2\n");
        }
        if let Some(saved) = saved {
            command.push_str(saved);
        }
        let mut child = Command::new("nft")
            .args(["-f", "-"])
            .stdin(Stdio::piped())
            .spawn()?;
        child.stdin.take().unwrap().write_all(command.as_bytes())?;
        if child.wait()?.success() {
            Ok(())
        } else {
            Err(ApplyError::System("无法恢复上次的 Hy2 规则".into()))
        }
    }

    fn sync_ufw(&self, specs: &[String]) -> Option<String> {
        let helper = Path::new("/usr/local/lib/vps-sub-meter/net.sh");
        if !helper.is_file() {
            return Some("找不到 net.sh，无法同步 UFW".into());
        }
        match Command::new(helper)
            .arg("reconcile-ufw")
            .args(specs)
            .output()
        {
            Ok(out) if out.status.success() => None,
            Ok(out) => {
                let err = String::from_utf8_lossy(&out.stderr).trim().to_owned();
                let msg = if err.is_empty() {
                    format!("UFW 规则同步退出码: {}", out.status)
                } else {
                    format!("UFW 规则同步失败: {err}")
                };
                Some(msg)
            }
            Err(err) => Some(format!("执行 UFW 同步失败: {err}")),
        }
    }

    fn prepare_argo(&self, ingress: &[u8]) -> Result<String, ApplyError> {
        let helper = Path::new("/usr/local/lib/vps-sub-meter/argo.sh");
        let file = tempfile::NamedTempFile::new()?;
        fs::write(file.path(), ingress)?;
        let output = Command::new(helper)
            .arg("prepare-connector")
            .arg(file.path())
            .output()?;
        let binary = String::from_utf8_lossy(&output.stdout);
        let binary = binary.trim();
        if !output.status.success()
            || !Path::new(binary).is_absolute()
            || binary.chars().any(char::is_whitespace)
        {
            return Err(ApplyError::System(
                "cloudflared 安装或候选回源校验失败".into(),
            ));
        }
        Ok(binary.into())
    }

    fn verify_argo_ready(&self) -> Result<(), ApplyError> {
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            if self.is_active(ARGO_SERVICE)
                && Command::new("curl")
                    .args([
                        "--disable",
                        "--noproxy",
                        "*",
                        "--fail",
                        "--silent",
                        "--max-time",
                        "1",
                        "http://127.0.0.1:20241/ready",
                    ])
                    .output()
                    .ok()
                    .filter(|output| output.status.success())
                    .and_then(|output| {
                        serde_json::from_slice::<serde_json::Value>(&output.stdout).ok()
                    })
                    .and_then(|json| json.get("readyConnections")?.as_u64())
                    .is_some_and(|count| count > 0)
            {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(ApplyError::System("cloudflared 未建立就绪连接".into()));
            }
            std::thread::sleep(Duration::from_millis(300));
        }
    }

    fn fix_permissions(&self, gen_dir: &Path) {
        fix_live_permissions(gen_dir);
    }

    fn sync_external_cert(
        &self,
        sni: &str,
        cert_path: &str,
        key_path: &str,
        cert_base: &Path,
    ) -> Result<(), ApplyError> {
        let helper = Path::new("/usr/local/lib/vps-sub-meter/cert.sh");
        if !helper.is_file() {
            return Err(ApplyError::System(
                "找不到 /usr/local/lib/vps-sub-meter/cert.sh".into(),
            ));
        }
        let mut command = Command::new(helper);
        command.arg("import-external").arg("--no-reload");
        command.env("VSM_ROOT", "/").env("CERT_BASE", cert_base);
        let out = command.args([sni, cert_path, key_path]).output()?;
        if out.status.success() {
            Ok(())
        } else {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_owned();
            Err(ApplyError::System(if err.is_empty() {
                format!("外部证书导入校验失败（退出码 {}）", out.status)
            } else {
                format!("外部证书导入校验失败: {err}")
            }))
        }
    }

    fn verify_serve_ready(
        &self,
        root: &Path,
        config: &Config,
        old_pid: Option<u32>,
        restarted: bool,
    ) -> Result<(), ApplyError> {
        let deadline = Instant::now() + Duration::from_secs(4);
        let ready_path = root.join(SERVE_READY_REL);
        let expected_tls = config
            .has_tls_domain()
            .then(|| {
                crate::serve::tls_fingerprint(Path::new(
                    &render::cert_paths(root, config).fullchain,
                ))
            })
            .transpose()?;
        let listeners: Vec<_> = config
            .enabled_listeners()?
            .into_iter()
            .filter(|listener| listener.owner == "vsm-serve")
            .map(|listener| format!("{}:{}", listener.bind, listener.port))
            .collect();

        let probe_port = if config.is_ip_mode() {
            config.server.http_fallback_port
        } else if config.xray_fronts_443() {
            config.server.loopback_https_port
        } else {
            config.server.https_port
        };

        loop {
            let active = self.is_active("vps-sub-meter.service");
            let current_pid = self.main_pid("vps-sub-meter.service");
            let pid_fresh = !restarted || old_pid.is_none() || current_pid != old_pid;
            let ready_ok = store::read_runtime_state(&ready_path)
                .ok()
                .and_then(|bytes| serde_json::from_slice::<ServeReady>(&bytes).ok())
                .is_some_and(|ready| {
                    let pid_matches = current_pid == Some(ready.pid);
                    let tls_ok = expected_tls.as_ref().is_none_or(|expected| {
                        ready.tls_ready && ready.tls_fingerprint.as_ref() == Some(expected)
                    });
                    pid_matches
                        && tls_ok
                        && ready.listeners.len() == listeners.len()
                        && listeners
                            .iter()
                            .all(|listener| ready.listeners.contains(listener))
                });
            let tcp_ok = TcpStream::connect_timeout(
                &SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), probe_port),
                Duration::from_millis(200),
            )
            .is_ok();

            if active && pid_fresh && ready_ok && tcp_ok {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(ApplyError::System(format!(
                    "vps-sub-meter.service 就绪检查超时（active={active}, ready_ok={ready_ok}, tcp_ok={tcp_ok}）"
                )));
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    fn verify_unit_active(&self, unit: &str) -> Result<(), ApplyError> {
        let deadline = Instant::now() + Duration::from_millis(2500);
        loop {
            if self.is_active(unit) {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(ApplyError::System(format!("{unit} 启动后未能保持活跃")));
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    #[cfg(target_os = "linux")]
    fn verify_core_ready(&self, unit: &str, listeners: &[ListenerSpec]) -> Result<(), ApplyError> {
        let deadline = Instant::now() + Duration::from_secs(4);
        loop {
            if let Some(pid) = self.main_pid(unit)
                && self.is_active(unit)
                && core_listeners_match(pid, listeners)?
            {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(ApplyError::System(format!(
                    "{unit} 未绑定候选 TCP / UDP 监听"
                )));
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }
}

pub(crate) fn project_owns_listener(listener: &ListenerSpec) -> bool {
    #[cfg(target_os = "linux")]
    {
        let ops = LiveHostOps;
        [
            "vps-sub-meter.service",
            "vps-sub-meter-xray.service",
            "vps-sub-meter-singbox.service",
        ]
        .into_iter()
        .filter_map(|unit| ops.main_pid(unit))
        .any(|pid| core_listeners_match(pid, std::slice::from_ref(listener)).unwrap_or(false))
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = listener;
        false
    }
}

#[cfg(target_os = "linux")]
fn core_listeners_match(pid: u32, listeners: &[ListenerSpec]) -> Result<bool, ApplyError> {
    use crate::config::Transport;
    for (transport, flags) in [(Transport::Tcp, "-Hlntp"), (Transport::Udp, "-Hlnup")] {
        let mut expected = listeners
            .iter()
            .filter(|listener| listener.transport == transport)
            .peekable();
        if expected.peek().is_none() {
            continue;
        }
        let output = Command::new("ss").arg(flags).output()?;
        if !output.status.success() {
            return Err(ApplyError::System("无法查询本机监听套接字".into()));
        }
        let output = String::from_utf8_lossy(&output.stdout);
        let owner = format!("pid={pid},");
        for listener in expected {
            let bind = listener.bind.as_str();
            if !output
                .lines()
                .filter(|line| line.contains(&owner))
                .any(|line| {
                    let Some((addr, port)) = line
                        .split_whitespace()
                        .nth(3)
                        .and_then(|value| value.rsplit_once(':'))
                    else {
                        return false;
                    };
                    let addr = addr.trim_matches(['[', ']']);
                    let expected = bind.parse::<IpAddr>();
                    port.parse::<u16>() == Ok(listener.port)
                        && (addr.parse::<IpAddr>() == expected && expected.is_ok()
                            || addr == "*"
                                && expected.is_ok_and(|address| address.is_unspecified()))
                })
            {
                return Ok(false);
            }
        }
    }
    Ok(true)
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::core_listeners_match;
    use crate::config::{ListenerSpec, Transport};
    use std::net::{TcpListener, UdpSocket};

    #[test]
    fn readiness_checks_actual_tcp_and_udp_socket_ownership() {
        let tcp = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let udp = UdpSocket::bind(("127.0.0.1", 0)).unwrap();
        let listener = |port, transport| ListenerSpec {
            transport,
            bind: "127.0.0.1".into(),
            port,
            end_port: None,
            purpose: "readiness-test".into(),
            owner: "test".into(),
            sni_shared: false,
        };
        let listeners = [
            listener(tcp.local_addr().unwrap().port(), Transport::Tcp),
            listener(udp.local_addr().unwrap().port(), Transport::Udp),
        ];
        assert!(core_listeners_match(std::process::id(), &listeners).unwrap());
        assert!(!core_listeners_match(0, &listeners).unwrap());
        drop(udp);
        assert!(!core_listeners_match(std::process::id(), &listeners).unwrap());
    }
}
