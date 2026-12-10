// SPDX-License-Identifier: Apache-2.0

//! Generates a semantic convention registry file by inferring the schema from OTLP messages.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use clap::{Args, ValueEnum};
use log::info;
use weaver_infer::AccumulatedSamples;
use weaver_live_check::sample_resource::SampleResource;
use weaver_live_check::sample_span::{SampleSpan, SampleSpanEvent};
use weaver_live_check::Sample;
use weaver_semconv::semconv::Versioned;

use super::otlp::conversion::{
    otlp_log_record_to_sample_log, otlp_metric_to_sample, otlp_profile_to_sample,
    sample_attribute_from_key_value, span_kind_from_otlp_kind, status_from_otlp_status,
};
use super::otlp::grpc_stubs::proto::resource::v1::Resource;
use super::otlp::{listen_otlp_requests, ListenerPorts, OtlpRequest};
use crate::registry::cue::cue_error;
use crate::registry::load_config;
use crate::{DiagnosticArgs, ExitDirectives};
use weaver_common::diagnostic::DiagnosticMessages;
use weaver_common::log_success;
use weaver_common::vdir::VirtualDirectoryLoader;
use weaver_config::{WeaverCommand, WeaverConfig};
use weaver_macros::weaver_command;

#[derive(Clone, Copy, Debug, ValueEnum)]
enum InferOutputFormat {
    /// An inferred v2 YAML definition.
    Yaml,
    /// A typed CUE proposal that requires review before publication.
    Cue,
}

/// Infer a semantic convention registry by observing live OTLP telemetry.
#[weaver_command(
    section = "infer",
    config_type = "::weaver_config::InferConfig",
    no_policy
)]
#[derive(Debug, Args, WeaverCommand)]
pub struct RegistryInferArgs {
    /// Parameters to specify the diagnostic format.
    #[command(flatten)]
    #[shared(diagnostic)]
    pub diagnostic: DiagnosticArgs,

    /// Output folder for the inferred registry draft.
    #[arg(short, long)]
    #[config(default = "./inferred-registry/")]
    output: Option<PathBuf>,

    /// Output format. CUE writes a typed proposal without overwriting an existing file.
    #[arg(long, value_enum, default_value = "yaml")]
    format: InferOutputFormat,

    /// Address used by the gRPC and HTTP OTLP listeners and the admin port. [default: 127.0.0.1]
    #[arg(long)]
    #[config(path = "otlp.grpc_address")]
    otlp_grpc_address: Option<String>,

    /// Port used by the gRPC OTLP listener. [default: 4317]
    #[arg(long)]
    #[config(path = "otlp.grpc_port")]
    otlp_grpc_port: Option<u16>,

    /// Port used by the HTTP OTLP listener (binary protobuf). [default: 4318]
    #[arg(long)]
    #[config(path = "otlp.http_port")]
    otlp_http_port: Option<u16>,

    /// Port used by the HTTP admin server (endpoints: /stop). [default: 8080]
    #[arg(long)]
    #[config(path = "otlp.admin_port")]
    admin_port: Option<u16>,

    /// Seconds of inactivity before auto-stop (0 = never). [default: 60]
    #[arg(long)]
    #[config(path = "otlp.inactivity_timeout")]
    inactivity_timeout: Option<u64>,
}

/// Accumulates resource attributes from an OTLP Resource into the accumulator.
fn accumulate_resource(resource: Option<Resource>, accumulator: &mut AccumulatedSamples) {
    if let Some(resource) = resource {
        let mut sample_resource = SampleResource {
            attributes: Vec::new(),
            live_check_result: None,
        };
        for attribute in resource.attributes {
            sample_resource
                .attributes
                .push(sample_attribute_from_key_value(&attribute));
        }
        accumulator.add_sample(Sample::Resource(sample_resource));
    }
}

fn process_otlp_request(request: OtlpRequest, accumulator: &mut AccumulatedSamples) -> bool {
    match request {
        OtlpRequest::Logs(logs) => {
            for resource_log in logs.resource_logs {
                accumulate_resource(resource_log.resource, accumulator);

                for scope_log in resource_log.scope_logs {
                    for log_record in scope_log.log_records {
                        let sample_log = otlp_log_record_to_sample_log(&log_record);
                        accumulator.add_sample(Sample::Log(sample_log));
                    }
                }
            }
            true
        }
        OtlpRequest::Metrics(metrics) => {
            for resource_metric in metrics.resource_metrics {
                accumulate_resource(resource_metric.resource, accumulator);

                for scope_metric in resource_metric.scope_metrics {
                    for metric in scope_metric.metrics {
                        let sample_metric = otlp_metric_to_sample(metric);
                        accumulator.add_sample(Sample::Metric(sample_metric));
                    }
                }
            }
            true
        }
        OtlpRequest::Traces(trace) => {
            for resource_span in trace.resource_spans {
                accumulate_resource(resource_span.resource, accumulator);

                for scope_span in resource_span.scope_spans {
                    for span in scope_span.spans {
                        let span_kind = span.kind();
                        let mut sample_span = SampleSpan {
                            name: span.name,
                            kind: span_kind_from_otlp_kind(span_kind),
                            r#type: None,
                            status: status_from_otlp_status(span.status),
                            attributes: Vec::new(),
                            span_events: Vec::new(),
                            span_links: Vec::new(),
                            instrumentation_scope: None,
                            live_check_result: None,
                            resource: None,
                            trace_id: None,
                            span_id: None,
                            parent_span_id: None,
                            trace_state: None,
                            start_time: None,
                            end_time: None,
                        };
                        for attribute in span.attributes {
                            sample_span
                                .attributes
                                .push(sample_attribute_from_key_value(&attribute));
                        }
                        for event in span.events {
                            let mut sample_event = SampleSpanEvent {
                                resource: None,
                                instrumentation_scope: None,
                                name: event.name,
                                attributes: Vec::new(),
                                live_check_result: None,
                                timestamp: None,
                            };
                            for attribute in event.attributes {
                                sample_event
                                    .attributes
                                    .push(sample_attribute_from_key_value(&attribute));
                            }
                            sample_span.span_events.push(sample_event);
                        }
                        accumulator.add_sample(Sample::Span(sample_span));
                    }
                }
            }
            true
        }
        OtlpRequest::Profiles(profiles) => {
            let dictionary = profiles.dictionary;
            for resource_profile in profiles.resource_profiles {
                accumulate_resource(resource_profile.resource, accumulator);

                for scope_profile in resource_profile.scope_profiles {
                    for profile in &scope_profile.profiles {
                        let sample_profile = otlp_profile_to_sample(profile, dictionary.as_ref());
                        accumulator.add_sample(Sample::Profile(sample_profile));
                    }
                }
            }
            true
        }
        OtlpRequest::Stop(signal) => {
            info!("Received stop signal: {}", signal);
            false
        }
        OtlpRequest::Error(e) => {
            info!("Received error: {:?}", e);
            true // Continue processing
        }
    }
}

fn write_cue_proposal(output: &Path, definition: Versioned) -> Result<PathBuf, DiagnosticMessages> {
    let definition = serde_json::to_value(definition).map_err(cue_error)?;
    let json = serde_json::to_string_pretty(&definition).map_err(cue_error)?;
    let proposal = format!(
        "{}\ninference: #InferenceProposal & {{definition: {json}}}\n",
        include_str!("../../cue-native/infer-proposal.cue")
    );
    // Validate before touching the output directory.
    let mut staged = tempfile::Builder::new()
        .suffix(".cue")
        .tempfile()
        .map_err(cue_error)?;
    staged.write_all(proposal.as_bytes()).map_err(cue_error)?;
    let run_cue = |args: &[&str]| -> Result<Vec<u8>, DiagnosticMessages> {
        let result = Command::new("cue")
            .args(args)
            .arg(staged.path())
            .output()
            .map_err(|e| cue_error(format!("could not run cue on PATH: {e}")))?;
        if !result.status.success() {
            return Err(cue_error(format!(
                "inferred proposal rejected by cue {}: {}",
                args[0],
                String::from_utf8_lossy(&result.stderr).trim()
            )));
        }
        Ok(result.stdout)
    };
    let _ = run_cue(&["vet", "-c"])?;
    let exported = run_cue(&["export", "-e", "inference.definition", "--out", "json"])?;
    let readback: serde_json::Value = serde_json::from_slice(&exported).map_err(cue_error)?;
    if readback != definition {
        return Err(cue_error(
            "inferred proposal would change the v2 definition on re-export",
        ));
    }

    fs::create_dir_all(output).map_err(cue_error)?;
    let mut artifact = tempfile::NamedTempFile::new_in(output).map_err(cue_error)?;
    artifact.write_all(proposal.as_bytes()).map_err(cue_error)?;
    let path = output.join("registry.inferred.cue");
    let _ = artifact.persist_noclobber(&path).map_err(|e| {
        cue_error(format!(
            "could not publish inferred proposal {}: {e}",
            path.display()
        ))
    })?;
    Ok(path)
}

/// Infer a semantic convention registry from OTLP telemetry.
pub(crate) fn command(
    args: &RegistryInferArgs,
    cfg: Option<&WeaverConfig>,
    _vdir_loader: &VirtualDirectoryLoader,
) -> Result<ExitDirectives, DiagnosticMessages> {
    let cmd_config = load_config(args, cfg)?;
    let config = cmd_config.config;
    log::warn!(
        "The `registry infer` command is experimental and not yet stable. \
        The generated schema format, command options, and output may change in future versions."
    );

    let output = config.output;
    let grpc_address = config.otlp.grpc_address;
    let ports = ListenerPorts {
        grpc: config.otlp.grpc_port,
        http: config.otlp.http_port,
        admin: config.otlp.admin_port,
    };
    let inactivity_timeout = config.otlp.inactivity_timeout;

    info!("Weaver Registry Infer");
    info!("Starting OTLP gRPC server on {grpc_address}:{}", ports.grpc);

    // Start the OTLP gRPC server and get an iterator of requests
    let listener = listen_otlp_requests(
        &grpc_address,
        ports,
        Duration::from_secs(inactivity_timeout),
    )
    .map_err(DiagnosticMessages::from)?;

    info!(
        "OTLP gRPC server started on {} and OTLP HTTP server on {}. Waiting for telemetry...",
        listener.grpc_addr, listener.http_addr
    );
    info!(
        "To stop: press CTRL+C, send SIGHUP, or POST to http://{}/stop",
        listener.admin_addr
    );

    // Accumulate samples
    let mut accumulator = AccumulatedSamples::new();

    for request in listener.requests {
        if !process_otlp_request(request, &mut accumulator) {
            break;
        }
    }
    listener.handle.finish();

    let (resources, spans, metrics, events) = accumulator.stats();
    info!(
        "OTLP receiver stopped. Accumulated: {} resource attrs, {} spans, {} metrics, {} events",
        resources, spans, metrics, events
    );

    if accumulator.is_empty() {
        match args.format {
            InferOutputFormat::Yaml => info!("No telemetry data received. No YAML file generated."),
            InferOutputFormat::Cue => {
                info!("No telemetry data received. No CUE proposal generated.");
            }
        }
    } else {
        let definition = Versioned::V2(accumulator.to_semconv_spec());
        let output_path = match args.format {
            InferOutputFormat::Yaml => {
                fs::create_dir_all(&output).map_err(|e| {
                    DiagnosticMessages::from(super::otlp::Error::OtlpError {
                        error: format!("Failed to create output directory: {}", e),
                    })
                })?;

                let yaml = serde_saphyr::to_string(&definition).map_err(|e| {
                    DiagnosticMessages::from(super::otlp::Error::OtlpError {
                        error: format!("Failed to serialize YAML: {}", e),
                    })
                })?;

                let path = output.join("registry.yaml");
                fs::write(&path, yaml).map_err(|e| {
                    DiagnosticMessages::from(super::otlp::Error::OtlpError {
                        error: format!("Failed to write file: {}", e),
                    })
                })?;
                path
            }
            InferOutputFormat::Cue => write_cue_proposal(&output, definition)?,
        };
        info!("Generated registry file: {:?}", output_path);
    }

    log_success("Registry infer completed");

    Ok(ExitDirectives {
        exit_code: 0,
        warnings: None,
    })
}

#[cfg(test)]
mod tests {
    use super::RegistryInferArgs;

    #[test]
    fn test_config_cli_consistency() {
        use crate::registry::tests::assert_config_cli_consistency;
        assert_config_cli_consistency::<RegistryInferArgs>();
    }
}
