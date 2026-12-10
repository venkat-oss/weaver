// SPDX-License-Identifier: Apache-2.0

//! The OTLP/gRPC services and the OTLP/HTTP endpoints, as axum routers that
//! queue exports for the checker.

use std::collections::HashSet;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, State};
use axum::http::header::{CONTENT_ENCODING, CONTENT_TYPE};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::post;
use axum::Router;
use prost::Message;
use tonic::service::Routes;
use tonic::{Code, Request, Response, Status};

use super::admin::AppState;
use super::grpc_stubs::proto::collector::logs::v1::logs_service_server::{
    LogsService, LogsServiceServer,
};
use super::grpc_stubs::proto::collector::logs::v1::{
    ExportLogsServiceRequest, ExportLogsServiceResponse,
};
use super::grpc_stubs::proto::collector::metrics::v1::metrics_service_server::{
    MetricsService, MetricsServiceServer,
};
use super::grpc_stubs::proto::collector::metrics::v1::{
    ExportMetricsServiceRequest, ExportMetricsServiceResponse,
};
use super::grpc_stubs::proto::collector::profiles::v1development::profiles_service_server::{
    ProfilesService, ProfilesServiceServer,
};
use super::grpc_stubs::proto::collector::profiles::v1development::{
    ExportProfilesServiceRequest, ExportProfilesServiceResponse,
};
use super::grpc_stubs::proto::collector::trace::v1::trace_service_server::{
    TraceService, TraceServiceServer,
};
use super::grpc_stubs::proto::collector::trace::v1::{
    ExportTraceServiceRequest, ExportTraceServiceResponse,
};
use super::grpc_stubs::proto::common::v1::{any_value::Value, KeyValue};
use super::grpc_stubs::proto::metrics::v1::{
    metric::Data, number_data_point::Value as PointValue, AggregationTemporality,
};
use super::OtlpRequest;

/// Export admission is separate from checking and applies before acknowledging a queue write.
#[derive(Clone, Copy)]
pub enum OtlpAdmission {
    All,
    LoopbackScalarSpans,
    LoopbackIntegerGauge,
    LoopbackNumericGauge,
    LoopbackCumulativeCounter,
}

impl OtlpAdmission {
    pub(super) fn is_bounded(self) -> bool {
        !matches!(self, Self::All)
    }
}

const MAX_CUE_EXPORTS: usize = 64;
const MAX_CUE_ATTRIBUTES: usize = 32;
const MAX_CUE_NUMBER_POINTS: usize = 32;
const MAX_CUE_TEXT_BYTES: usize = 4096;

#[derive(Clone, Copy)]
enum NumberLane {
    IntegerGauge,
    NumericGauge,
    CumulativeCounter,
}

fn check_cue_number_export(request: &OtlpRequest, lane: NumberLane) -> Result<(), Status> {
    let counter = matches!(lane, NumberLane::CumulativeCounter);
    let numeric = !matches!(lane, NumberLane::IntegerGauge);
    let shape = || {
        Status::invalid_argument(match lane {
            NumberLane::IntegerGauge => "CUE OTLP gauge exports require exactly one context-free integer gauge point",
            NumberLane::NumericGauge => "CUE OTLP numeric gauge exports require 1–32 context-free integer or finite double points",
            NumberLane::CumulativeCounter => "CUE OTLP cumulative counter exports require 1–32 context-free nonnegative finite numeric points with start times in a monotonic cumulative Sum",
        })
    };
    let OtlpRequest::Metrics(metrics) = request else {
        return Err(shape());
    };
    let [resource] = metrics.resource_metrics.as_slice() else {
        return Err(shape());
    };
    let [scope] = resource.scope_metrics.as_slice() else {
        return Err(shape());
    };
    let [metric] = scope.metrics.as_slice() else {
        return Err(shape());
    };
    let points = match &metric.data {
        Some(Data::Gauge(gauge)) if !counter => &gauge.data_points,
        Some(Data::Sum(sum))
            if counter
                && sum.is_monotonic
                && sum.aggregation_temporality == AggregationTemporality::Cumulative as i32 =>
        {
            &sum.data_points
        }
        _ => return Err(shape()),
    };
    let max_points = if numeric { MAX_CUE_NUMBER_POINTS } else { 1 };
    if resource.resource.is_some()
        || !resource.schema_url.is_empty()
        || scope.scope.is_some()
        || !scope.schema_url.is_empty()
        || !metric.description.is_empty()
        || !metric.metadata.is_empty()
        || !(1..=max_points).contains(&points.len())
        || points.iter().any(|point| {
            let supported_value = match point.value {
                Some(PointValue::AsInt(value)) => !counter || value >= 0,
                Some(PointValue::AsDouble(value)) => {
                    numeric && value.is_finite() && (!counter || value >= 0.0)
                }
                None => false,
            };
            !supported_value
                || !point.attributes.is_empty()
                || !point.exemplars.is_empty()
                || point.flags != 0
                || point.time_unix_nano == 0
                || point.time_unix_nano > i64::MAX as u64
                || (counter && point.start_time_unix_nano == 0)
                || point.start_time_unix_nano > point.time_unix_nano
        })
        || metric.name.is_empty()
        || [metric.name.len(), metric.unit.len()]
            .into_iter()
            .any(|size| size > MAX_CUE_TEXT_BYTES)
    {
        return Err(shape());
    }
    Ok(())
}

fn check_cue_export(request: &OtlpRequest) -> Result<(), Status> {
    let OtlpRequest::Traces(traces) = request else {
        return Err(Status::invalid_argument(
            "CUE OTLP mode accepts only trace exports",
        ));
    };
    let [resource] = traces.resource_spans.as_slice() else {
        return Err(Status::invalid_argument(
            "CUE OTLP exports must contain exactly one span",
        ));
    };
    let [scope] = resource.scope_spans.as_slice() else {
        return Err(Status::invalid_argument(
            "CUE OTLP exports must contain exactly one span",
        ));
    };
    let [span] = scope.spans.as_slice() else {
        return Err(Status::invalid_argument(
            "CUE OTLP exports must contain exactly one span",
        ));
    };
    if !resource.schema_url.is_empty()
        || !span.events.is_empty()
        || !span.links.is_empty()
        || span.dropped_attributes_count != 0
        || span.dropped_events_count != 0
        || span.dropped_links_count != 0
    {
        return Err(Status::invalid_argument(
            "CUE OTLP spans do not accept resource schema URLs, events, links, or dropped span items",
        ));
    }
    let resource_attributes = if let Some(resource) = &resource.resource {
        if resource.dropped_attributes_count != 0 || !resource.entity_refs.is_empty() {
            return Err(Status::invalid_argument(
                "CUE OTLP resources do not accept entity references or dropped attributes",
            ));
        }
        resource.attributes.as_slice()
    } else {
        &[]
    };
    let scope_attributes = if let Some(instrumentation) = &scope.scope {
        if instrumentation.name.is_empty()
            || instrumentation.name.len() > MAX_CUE_TEXT_BYTES
            || instrumentation.version.len() > MAX_CUE_TEXT_BYTES
            || instrumentation.dropped_attributes_count != 0
        {
            return Err(Status::invalid_argument(
                "CUE OTLP scope objects require a bounded, nonempty name, bounded version, and no dropped attributes",
            ));
        }
        instrumentation.attributes.as_slice()
    } else {
        &[]
    };
    if scope.schema_url.len() > MAX_CUE_TEXT_BYTES
        || resource_attributes.len() + scope_attributes.len() + span.attributes.len()
            > MAX_CUE_ATTRIBUTES
    {
        return Err(Status::invalid_argument(
            "CUE OTLP export exceeds the scope URL or combined attribute bounds",
        ));
    }
    if span.name.is_empty()
        || span.name.len() > MAX_CUE_TEXT_BYTES
        || span.r#type.len() > MAX_CUE_TEXT_BYTES
        || span.trace_state.len() > MAX_CUE_TEXT_BYTES
        || span.trace_id.len() != 16
        || span.trace_id.iter().all(|byte| *byte == 0)
        || span.span_id.len() != 8
        || span.span_id.iter().all(|byte| *byte == 0)
        || (!span.parent_span_id.is_empty()
            && (span.parent_span_id.len() != 8
                || span.parent_span_id.iter().all(|byte| *byte == 0)))
        || span
            .status
            .as_ref()
            .is_some_and(|status| status.message.len() > MAX_CUE_TEXT_BYTES)
    {
        return Err(Status::invalid_argument(
            "CUE OTLP span exceeds the scalar-span bounds",
        ));
    }
    // The pinned ingester emits resource and instrumentation scope samples before
    // their span and binds each context to this envelope, not to the span name.
    check_cue_attributes(resource_attributes, true)?;
    check_cue_attributes(scope_attributes, true)?;
    check_cue_attributes(&span.attributes, false)?;
    Ok(())
}

fn check_cue_attributes(attributes: &[KeyValue], unique: bool) -> Result<(), Status> {
    let mut keys = HashSet::new();
    for attr in attributes {
        let supported = match attr.value.as_ref().and_then(|v| v.value.as_ref()) {
            Some(Value::StringValue(value)) => value.len() <= MAX_CUE_TEXT_BYTES,
            Some(Value::IntValue(_) | Value::BoolValue(_)) => true,
            Some(Value::DoubleValue(value)) => value.is_finite(),
            _ => false,
        };
        if attr.key.is_empty() || attr.key.len() > MAX_CUE_TEXT_BYTES || !supported {
            return Err(Status::invalid_argument(
                "CUE OTLP requires bounded, nonempty attribute keys and scalar values",
            ));
        }
        if unique && (attr.key_strindex != 0 || !keys.insert(attr.key.as_str())) {
            return Err(Status::invalid_argument(
                "CUE OTLP context attribute keys must be unique literal strings",
            ));
        }
    }
    Ok(())
}

/// Queues OTLP exports for the checker.
///
/// An export is acknowledged only after it is queued, so an exporter that waits
/// for the acknowledgement knows its data is ahead of any later `Stop`.
#[derive(Clone)]
pub struct OtlpReceiver {
    state: Arc<AppState>,
    admission: OtlpAdmission,
    admitted: Arc<AtomicUsize>,
}

impl OtlpReceiver {
    pub fn new(state: Arc<AppState>, admission: OtlpAdmission) -> Self {
        Self {
            state,
            admission,
            admitted: Arc::new(AtomicUsize::new(0)),
        }
    }

    /// The four OTLP/gRPC services as an axum router, ready to merge or serve.
    pub fn grpc_router(&self) -> Router {
        Routes::new(LogsServiceServer::new(self.clone()))
            .add_service(MetricsServiceServer::new(self.clone()))
            .add_service(TraceServiceServer::new(self.clone()))
            .add_service(ProfilesServiceServer::new(self.clone()))
            .into_axum_router()
    }

    /// The OTLP/HTTP endpoints as an axum router. They accept binary protobuf.
    pub fn http_router(&self) -> Router {
        Router::new()
            .route("/v1/logs", post(export_http::<ExportLogsServiceRequest>))
            .route(
                "/v1/metrics",
                post(export_http::<ExportMetricsServiceRequest>),
            )
            .route("/v1/traces", post(export_http::<ExportTraceServiceRequest>))
            .route(
                "/v1development/profiles",
                post(export_http::<ExportProfilesServiceRequest>),
            )
            .layer(DefaultBodyLimit::max(MAX_HTTP_BODY_BYTES))
            .with_state(self.clone())
    }

    /// Queues one export. Fails once the checker has stopped reading.
    async fn forward(&self, request: OtlpRequest) -> Result<(), Status> {
        if self.admission.is_bounded() {
            // Invalid data never reaches the checker. Reserve channel space before
            // consuming a slot, so cancelling a wait does not use this run's budget.
            match self.admission {
                OtlpAdmission::LoopbackScalarSpans => check_cue_export(&request)?,
                OtlpAdmission::LoopbackIntegerGauge => {
                    check_cue_number_export(&request, NumberLane::IntegerGauge)?
                }
                OtlpAdmission::LoopbackNumericGauge => {
                    check_cue_number_export(&request, NumberLane::NumericGauge)?
                }
                OtlpAdmission::LoopbackCumulativeCounter => {
                    check_cue_number_export(&request, NumberLane::CumulativeCounter)?
                }
                OtlpAdmission::All => unreachable!("only bounded lanes require admission"),
            }
            let gate = self.state.ordered_end.as_ref().ok_or_else(|| {
                Status::internal("CUE OTLP admission requires ordered termination")
            })?;
            let ended = gate.lock().await;
            if *ended || !self.state.is_receiving() {
                return Err(Status::unavailable("the OTLP receiver has stopped"));
            }
            // The gate serializes every scoped export's budget check and charge.
            if self.admitted.load(Ordering::Relaxed) >= MAX_CUE_EXPORTS {
                return Err(Status::resource_exhausted(
                    "CUE OTLP run admits at most 64 exports",
                ));
            }
            let permit = self
                .state
                .exports
                .reserve()
                .await
                .map_err(|_| Status::unavailable("the OTLP receiver has stopped"))?;
            let _ = self.admitted.fetch_add(1, Ordering::Relaxed);
            self.state.touch();
            permit.send(request);
            drop(ended);
            Ok(())
        } else {
            self.state.touch();
            self.state
                .exports
                .send(request)
                .await
                .map_err(|_| Status::unavailable("the OTLP receiver has stopped"))
        }
    }
}

#[tonic::async_trait]
impl LogsService for OtlpReceiver {
    async fn export(
        &self,
        request: Request<ExportLogsServiceRequest>,
    ) -> Result<Response<ExportLogsServiceResponse>, Status> {
        self.forward(OtlpRequest::Logs(request.into_inner()))
            .await?;
        Ok(Response::new(ExportLogsServiceResponse {
            partial_success: None,
        }))
    }
}

#[tonic::async_trait]
impl MetricsService for OtlpReceiver {
    async fn export(
        &self,
        request: Request<ExportMetricsServiceRequest>,
    ) -> Result<Response<ExportMetricsServiceResponse>, Status> {
        self.forward(OtlpRequest::Metrics(request.into_inner()))
            .await?;
        Ok(Response::new(ExportMetricsServiceResponse {
            partial_success: None,
        }))
    }
}

#[tonic::async_trait]
impl TraceService for OtlpReceiver {
    async fn export(
        &self,
        request: Request<ExportTraceServiceRequest>,
    ) -> Result<Response<ExportTraceServiceResponse>, Status> {
        self.forward(OtlpRequest::Traces(request.into_inner()))
            .await?;
        Ok(Response::new(ExportTraceServiceResponse {
            partial_success: None,
        }))
    }
}

#[tonic::async_trait]
impl ProfilesService for OtlpReceiver {
    async fn export(
        &self,
        request: Request<ExportProfilesServiceRequest>,
    ) -> Result<Response<ExportProfilesServiceResponse>, Status> {
        self.forward(OtlpRequest::Profiles(request.into_inner()))
            .await?;
        Ok(Response::new(ExportProfilesServiceResponse {
            partial_success: None,
        }))
    }
}

/// The largest OTLP/HTTP request body accepted.
const MAX_HTTP_BODY_BYTES: usize = 20 * 1024 * 1024;

/// The content type of a binary protobuf OTLP/HTTP body.
const PROTOBUF: &str = "application/x-protobuf";

/// An export request that has an OTLP/HTTP endpoint.
trait HttpExport: Message + Default + Into<OtlpRequest> {
    /// The message that acknowledges the export.
    type Response: Message + Default;
}

impl HttpExport for ExportLogsServiceRequest {
    type Response = ExportLogsServiceResponse;
}

impl HttpExport for ExportMetricsServiceRequest {
    type Response = ExportMetricsServiceResponse;
}

impl HttpExport for ExportTraceServiceRequest {
    type Response = ExportTraceServiceResponse;
}

impl HttpExport for ExportProfilesServiceRequest {
    type Response = ExportProfilesServiceResponse;
}

/// `google.rpc.Status`, the body of an OTLP/HTTP error response.
#[derive(Clone, PartialEq, Message)]
struct HttpStatus {
    #[prost(int32, tag = "1")]
    code: i32,
    #[prost(string, tag = "2")]
    message: String,
}

fn protobuf_response(status: StatusCode, message: &impl Message) -> axum::response::Response {
    (status, [(CONTENT_TYPE, PROTOBUF)], message.encode_to_vec()).into_response()
}

fn http_error(status: StatusCode, code: Code, message: &str) -> axum::response::Response {
    protobuf_response(
        status,
        &HttpStatus {
            code: code as i32,
            message: message.to_owned(),
        },
    )
}

/// Whether the body is uncompressed binary protobuf.
fn is_plain_protobuf(headers: &HeaderMap) -> bool {
    let header = |name| headers.get(name).and_then(|value| value.to_str().ok());
    let media_type = header(CONTENT_TYPE)
        .and_then(|value| value.split(';').next())
        .map(str::trim);
    let encoding = header(CONTENT_ENCODING).unwrap_or("identity");
    media_type.is_some_and(|media_type| media_type.eq_ignore_ascii_case(PROTOBUF))
        && encoding.eq_ignore_ascii_case("identity")
}

/// Handles one OTLP/HTTP export.
async fn export_http<T: HttpExport>(
    State(receiver): State<OtlpReceiver>,
    headers: HeaderMap,
    body: Bytes,
) -> axum::response::Response {
    if !is_plain_protobuf(&headers) {
        return http_error(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            Code::InvalidArgument,
            "only uncompressed application/x-protobuf bodies are supported",
        );
    }
    let Ok(request) = T::decode(body) else {
        return http_error(
            StatusCode::BAD_REQUEST,
            Code::InvalidArgument,
            "the body is not a valid OTLP export request",
        );
    };
    match receiver.forward(request.into()).await {
        Ok(()) => protobuf_response(StatusCode::OK, &T::Response::default()),
        Err(status) => {
            let http_status = match status.code() {
                Code::InvalidArgument => StatusCode::BAD_REQUEST,
                Code::ResourceExhausted => StatusCode::TOO_MANY_REQUESTS,
                _ => StatusCode::SERVICE_UNAVAILABLE,
            };
            http_error(http_status, status.code(), status.message())
        }
    }
}

#[cfg(test)]
mod tests {
    use tokio::sync::mpsc;

    use super::*;
    use crate::registry::otlp::grpc_stubs::proto::trace::v1::{ResourceSpans, ScopeSpans, Span};
    use crate::registry::otlp::StopSignal;

    fn bare_export() -> OtlpRequest {
        OtlpRequest::Traces(ExportTraceServiceRequest {
            resource_spans: vec![ResourceSpans {
                scope_spans: vec![ScopeSpans {
                    spans: vec![Span {
                        name: "accepted".to_owned(),
                        span_id: vec![1; 8],
                        trace_id: vec![2; 16],
                        ..Default::default()
                    }],
                    ..Default::default()
                }],
                ..Default::default()
            }],
        })
    }

    #[tokio::test]
    async fn scoped_export_is_not_acknowledged_behind_a_terminal_marker() {
        let (tx, mut rx) = mpsc::channel(4);
        let state = Arc::new(AppState::new(tx, true));
        let receiver = OtlpReceiver::new(state.clone(), OtlpAdmission::LoopbackScalarSpans);
        receiver.forward(bare_export()).await.expect("first export");
        assert!(
            state
                .end_run(OtlpRequest::Stop(StopSignal::AdminStop), None)
                .await
        );
        // The consumer has not received the Stop yet: channel closed alone
        // cannot protect this intermediate state.
        assert!(state.is_receiving());
        let error = receiver
            .forward(bare_export())
            .await
            .expect_err("late export");
        assert_eq!(error.code(), Code::Unavailable);
        assert!(matches!(rx.try_recv(), Ok(OtlpRequest::Traces(_))));
        assert!(matches!(
            rx.try_recv(),
            Ok(OtlpRequest::Stop(StopSignal::AdminStop))
        ));
        assert!(rx.try_recv().is_err());
    }
}
