use std::net::SocketAddr;
use std::path::PathBuf;

use anyhow::Result;
use clap::{Parser, Subcommand};
use maxgus_discovery::{default_application_dirs, discover_apps_in};
use maxgus_protocol::PROTOCOL_VERSION;
use maxgus_transport::certs::{HostPki, detect_primary_ipv4};
use maxgus_transport::pairing::create_pairing_token;
use maxgus_transport::server::RunningServer;
use maxgus_transport::{DEFAULT_LISTEN_PORT, ServerTransportConfig};
use tokio::sync::watch;
use tracing::info;

#[derive(Debug, Parser)]
#[command(
    name = "maxgus-mirror-daemon",
    about = "Linux companion daemon for Maxgus-mirror (Remote Wayland over QUIC + mTLS)"
)]
struct Cli {
    /// Directory storing Host CA, server certificates, and pairing state.
    #[arg(long, global = true)]
    cert_dir: Option<PathBuf>,

    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Start the QUIC + TLS 1.3 + mTLS daemon (typically managed by systemd --user).
    Serve {
        /// UDP bind address for QUIC listener.
        #[arg(long, default_value_t = SocketAddr::from(([0, 0, 0, 0], DEFAULT_LISTEN_PORT)))]
        listen: SocketAddr,
        /// Additional DNS names or IPs to include in the server certificate SANs.
        #[arg(long = "san")]
        extra_sans: Vec<String>,
    },
    /// Generate a short-lived single-use pairing token for macOS mTLS bootstrap.
    Pair {
        /// Token validity duration in seconds.
        #[arg(long, default_value_t = 300)]
        ttl_seconds: u64,
        /// Output machine-readable JSON instead of human text.
        #[arg(long)]
        json: bool,
    },
    /// Scan XDG .desktop directories and list launchable applications.
    ListApps {
        /// Include entries marked Hidden=true or NoDisplay=true.
        #[arg(long)]
        include_hidden: bool,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let cli = Cli::parse();
    let mut base_config = ServerTransportConfig::default_config();
    if let Some(dir) = cli.cert_dir {
        base_config.cert_dir = dir;
    }

    match cli.command {
        Command::Serve { listen, extra_sans } => {
            base_config.listen_addr = listen;
            base_config.extra_sans = extra_sans;
            info!(
                protocol_version = PROTOCOL_VERSION,
                listen = %base_config.listen_addr,
                cert_dir = %base_config.cert_dir.display(),
                "starting maxgus-mirror-daemon"
            );

            let server = RunningServer::bind(&base_config)?;
            let (shutdown_tx, shutdown_rx) = watch::channel(false);

            tokio::spawn(async move {
                let _ = tokio::signal::ctrl_c().await;
                let _ = shutdown_tx.send(true);
            });

            server.run(shutdown_rx).await?;
        }
        Command::Pair { ttl_seconds, json } => {
            let pki = HostPki::load_or_init(&base_config.cert_dir, &[])?;
            let generated = create_pairing_token(&base_config.cert_dir, ttl_seconds)?;
            let lan_ip = detect_primary_ipv4()
                .map(|ip| ip.to_string())
                .unwrap_or_else(|| "127.0.0.1".to_string());

            if json {
                println!(
                    "{{\"token\":\"{}\",\"hostname\":\"{}\",\"ip\":\"{}\",\"port\":{},\"server_sha256\":\"{}\",\"ca_sha256\":\"{}\",\"ttl_seconds\":{}}}",
                    generated.token,
                    pki.hostname,
                    lan_ip,
                    DEFAULT_LISTEN_PORT,
                    pki.server_fingerprint_sha256(),
                    pki.ca_fingerprint_sha256(),
                    generated.ttl_seconds
                );
            } else {
                println!("Maxgus-mirror Pairing Token (single-use, expires in {}s)", generated.ttl_seconds);
                println!("  Token:         {}", generated.token);
                println!("  Host:          {} ({}:{})", pki.hostname, lan_ip, DEFAULT_LISTEN_PORT);
                println!("  Server SHA256: {}", pki.server_fingerprint_sha256());
                println!("  CA SHA256:     {}", pki.ca_fingerprint_sha256());
                println!("\nEnter this token in the Maxgus-mirror macOS app while `serve` is running.");
            }
        }
        Command::ListApps { include_hidden } => {
            let dirs = default_application_dirs();
            let apps = discover_apps_in(&dirs, include_hidden);
            println!("Discovered {} applications:", apps.len());
            for app in apps.iter().take(25) {
                println!("  - {:40} ({})", app.entry.id, app.entry.name);
            }
            if apps.len() > 25 {
                println!("  ... and {} more", apps.len() - 25);
            }
        }
    }

    Ok(())
}
