/// Generated gRPC code from proto/agent.proto
pub mod proto {
    tonic::include_proto!("cirunner.agent");
}

/// Generated gRPC code from proto/management.proto
pub mod management {
    tonic::include_proto!("cirunner.management");
}

// Re-export commonly used types at the crate root for convenience
pub use proto::agent_service_client::AgentServiceClient;
pub use proto::agent_service_server::{AgentService, AgentServiceServer};
pub use proto::registration_service_client::RegistrationServiceClient;
pub use proto::registration_service_server::{RegistrationService, RegistrationServiceServer};

pub use proto::{
    AgentMessage, AgentStatus, CapacityLimit, CommandAck, CommandResult, CoordinatorMessage,
    CreateRunnerCommand, CreateRunnerResult, DestroyRunnerCommand, DestroyRunnerResult,
    ForgejoRunner, HostMetrics, ImageInfo, ImageUpdate, LabelSet, LogBatch, LogRecord, Ping, Pong,
    RegisterRequest, RegisterResponse, RunnerEvent, RunnerTimings, UpdateImagesCommand,
    UpdateImagesResult, UploadLogsResponse, VmInfo,
};

// Re-export the payload enums for pattern matching
pub use proto::agent_message::Payload as AgentPayload;
pub use proto::command_result::Result as CommandResultPayload;
pub use proto::coordinator_message::Payload as CoordinatorPayload;
pub use proto::runner_event::RunnerEventType;

// Re-export management service types
pub use management::management_service_client::ManagementServiceClient;
pub use management::management_service_server::{ManagementService, ManagementServiceServer};
pub use management::{
    AgentInfo, CreateTokenRequest, CreateTokenResponse, DeleteTokenRequest, DeleteTokenResponse,
    ListAgentsRequest, ListAgentsResponse, ListTokensRequest, ListTokensResponse,
    RevokeAgentRequest, RevokeAgentResponse, TokenInfo,
};

#[cfg(test)]
mod tests {
    use super::*;
    use prost::Message;

    /// `AgentStatus` as coordinators and agents built before `host` know it, cut down to a few fields.
    #[derive(Clone, PartialEq, prost::Message)]
    struct StatusBeforeHost {
        #[prost(uint32, tag = "1")]
        active_vms: u32,
        #[prost(string, tag = "5")]
        hostname: String,
        #[prost(bool, tag = "15")]
        supports_image_checks: bool,
    }

    #[test]
    fn test_a_coordinator_without_host_metrics_reads_a_status_that_has_them() {
        let status = AgentStatus {
            active_vms: 2,
            hostname: "mac-studio-02".into(),
            supports_image_checks: true,
            host: Some(HostMetrics {
                sampled_at_ms: 1_700_000_000_000,
                cpu_cores: 24,
                cpu_usage: Some(0.81),
                memory_used_bytes: 98 << 30,
                memory_total_bytes: 128 << 30,
                storage_used_bytes: 1_570_000_000_000,
                storage_total_bytes: 2_000_000_000_000,
                cpu_model: "Apple M2 Ultra".into(),
                arch: "arm64".into(),
            }),
            ..Default::default()
        };

        let old = StatusBeforeHost::decode(status.encode_to_vec().as_slice()).unwrap();
        assert_eq!(
            old,
            StatusBeforeHost {
                active_vms: 2,
                hostname: "mac-studio-02".into(),
                supports_image_checks: true,
            }
        );
    }

    #[test]
    fn test_a_status_from_an_agent_without_host_metrics_has_none() {
        let old = StatusBeforeHost {
            active_vms: 1,
            hostname: "pve-01".into(),
            supports_image_checks: false,
        };

        let status = AgentStatus::decode(old.encode_to_vec().as_slice()).unwrap();
        assert_eq!(status.host, None);
        assert_eq!((status.active_vms, status.hostname.as_str()), (1, "pve-01"));
    }

    #[test]
    fn test_unmeasured_cpu_usage_is_unset_not_zero() {
        let sample = HostMetrics {
            cpu_usage: None,
            ..Default::default()
        };
        let idle = HostMetrics {
            cpu_usage: Some(0.0),
            ..Default::default()
        };

        let decode = |m: &HostMetrics| HostMetrics::decode(m.encode_to_vec().as_slice()).unwrap();
        assert_eq!(decode(&sample).cpu_usage, None);
        assert_eq!(decode(&idle).cpu_usage, Some(0.0));
    }
}
