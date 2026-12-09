//! Resource metric sampling for Tillandsias observability.
//!
//! This crate provides CPU, memory, disk-usage, disk-I/O, and cgroup-PSI
//! sampling primitives used to detect predictive saturation events (e.g., a
//! forge container climbing toward memory pressure before being OOM-killed).
//! Wave 13 landed CPU + memory; Wave 15 (OBS-016/OBS-017) extends with disk
//! I/O rates derived from `/proc/diskstats` and Pressure Stall Information
//! parsed from `/proc/pressure`. Order 333 adds per-container cgroup v2
//! samples ([`sample_containers`]) and per-mount cumulative I/O attribution
//! ([`sample_mount_io`]) for the control-wire `MetricsSnapshot` surface.
//!
//! @trace spec:observability-metrics, spec:resource-metric-collection
//! @cheatsheet observability/cheatsheet-metrics.md
//!
//! # Example
//!
//! ```no_run
//! use tillandsias_metrics::MetricsSampler;
//! use std::time::Duration;
//!
//! # async fn run() -> anyhow::Result<()> {
//! let mut sampler = MetricsSampler::new();
//! let cpu = sampler.sample_cpu();
//! let mem = sampler.sample_memory();
//! println!("cpu={:.1}% mem_used={}B", cpu.system_percent, mem.used_bytes);
//!
//! // Long-running background sampler:
//! let handle = tokio::spawn(async move {
//!     sampler.collect_continuous(Duration::from_secs(5)).await;
//! });
//! handle.abort();
//! # Ok(())
//! # }
//! ```

#![deny(missing_debug_implementations)]

pub mod ab_verdict;
mod container;
pub mod curated;
pub mod curated_digest;
pub mod curated_rollup;
mod dashboard;
mod error;
pub mod memory_stall;
mod models;
mod mount_io;
pub mod param_set;
pub mod prometheus_exporter;
mod sampler;
pub mod tuning_store;

pub use container::{ContainerMetric, sample_containers, sample_containers_from_ps_json};
pub use dashboard::{DashboardSnapshot, emit_dashboard_metric};
pub use error::MetricsError;
pub use models::{CpuMetric, DiskIoMetric, DiskMetric, MemoryMetric, PsiMetric};
pub use mount_io::{MountIoMetric, sample_mount_io, sample_mount_io_from_parts};
pub use sampler::{MetricsSampler, archive_old_metrics};
