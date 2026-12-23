use clap::{Parser, Subcommand, ValueEnum};
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, ValueEnum)]
pub enum ModeArg {
    Local,
    Tun,
}

#[derive(Debug, Parser)]
#[command(
    name = "chengliu-tui",
    version,
    about = "澄流 (Chengliu) · 无头 Linux 与 WSL2 sing-box 终端客户端"
)]
pub struct Cli {
    /// 指定数据与配置根目录（默认 $XDG_DATA_HOME/chengliu 或 ~/.local/share/chengliu）
    #[arg(long, global = true)]
    pub data_dir: Option<PathBuf>,

    /// 指定后台守护服务控制 Socket 路径（默认 /run/chengliu/control.sock 或 <data-dir>/control.sock）
    #[arg(long, global = true)]
    pub socket: Option<PathBuf>,

    /// 启动时切换代理接入模式（首次运行默认 tun；可选 local）
    #[arg(long, value_enum)]
    pub mode: Option<ModeArg>,

    /// 启动时覆盖本地代理监听端口（1024-65535）
    #[arg(long, value_parser = clap::value_parser!(u16).range(1024..))]
    pub port: Option<u16>,

    /// 子命令；省略时自动接入（或拉起）后台守护服务并进入全屏 TUI
    #[command(subcommand)]
    pub command: Option<Commands>,
}

#[derive(Debug, Subcommand)]
pub enum Commands {
    /// 启动后台常驻守护服务（前台运行，适合 systemd 或后台托管）
    Daemon,

    /// 通过后台守护服务启动连接（默认连接当前活动配置）
    Connect {
        /// 指定要连接的配置 ID（省略时使用当前活动配置）
        #[arg(long)]
        profile: Option<String>,
    },

    /// 通过后台守护服务断开当前连接（保留后台守护服务运行）
    Disconnect,

    /// 断开连接并优雅停止后台守护服务
    Stop,

    /// 检测无头 Linux / WSL2 环境、后台服务、TUN 权限、排除网段、DNS 与端口可用性
    Doctor,

    /// 管理官方受控 sing-box 内核
    Core {
        #[command(subcommand)]
        action: CoreCommand,
    },

    /// 非交互导入本地 JSON 或 URL 配置并执行规则暂存与内核检查
    Import {
        /// 本地 sing-box JSON 配置文件路径
        #[arg(long, conflicts_with = "url")]
        file: Option<PathBuf>,

        /// 远程配置订阅 URL
        #[arg(long, conflicts_with = "file")]
        url: Option<String>,

        /// 配置显示名称
        #[arg(long)]
        name: Option<String>,

        /// 允许明文 HTTP 订阅或规则来源
        #[arg(long, default_value_t = false)]
        allow_http: bool,

        /// 导入成功后立即设为当前活动配置
        #[arg(long, action = clap::ArgAction::Set, num_args = 0..=1, default_missing_value = "true", default_value_t = true)]
        activate: bool,
    },

    /// 输出当前已保存配置、内核与恢复状态摘要（支持 --json）
    Status {
        #[arg(long, default_value_t = false)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
pub enum CoreCommand {
    /// 查看当前内核版本、校验状态与安装目录
    Inspect,

    /// 在线下载或离线导入并校验官方 sing-box 内核
    Install {
        /// 从本地官方 .tar.gz / .zip 压缩包离线安装
        #[arg(long)]
        offline: Option<PathBuf>,
    },
}
