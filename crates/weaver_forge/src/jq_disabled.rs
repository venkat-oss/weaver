// SPDX-License-Identifier: Apache-2.0

//! Compatibility surface for identity template projection without jaq.

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::Arc,
};

use serde::Serialize;
use serde_json::Value;

use crate::error::Error;

/// Serialized input for an identity template.
#[derive(Clone)]
pub struct JqInput(Arc<Value>);

impl JqInput {
    /// Serialize once without a jq evaluator.
    pub fn new<T: Serialize>(value: &T) -> Result<Self, Error> {
        let json = serde_json::to_value(value).map_err(|e| Error::ContextSerializationFailed {
            error: e.to_string(),
        })?;
        Ok(Self(Arc::new(json)))
    }
}

/// Project an identity filter only; no executable jq is accepted.
pub fn execute_jq(
    input: &Value,
    filter_expr: &str,
    params: &BTreeMap<String, Value>,
) -> Result<Value, Error> {
    execute_jq_with_modules(input, filter_expr, params, Path::new("."), &[])
}

/// Project identity only, refusing any requested module.
pub fn execute_jq_with_modules(
    input: &Value,
    filter_expr: &str,
    _params: &BTreeMap<String, Value>,
    _module_base: &Path,
    modules: &[PathBuf],
) -> Result<Value, Error> {
    if filter_expr.trim() != "." || !modules.is_empty() {
        return Err(Error::JqUnavailable);
    }
    Ok(input.clone())
}

/// Project identity over a serialized input, refusing any requested module.
pub fn execute_jq_input(
    input: &JqInput,
    filter_expr: &str,
    params: &BTreeMap<String, Value>,
    module_base: &Path,
    modules: &[PathBuf],
) -> Result<Value, Error> {
    execute_jq_with_modules(&input.0, filter_expr, params, module_base, modules)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_keeps_json_but_does_not_execute_jq_or_modules() {
        let input = serde_json::json!({"i": 9007199254740993_u64, "v": [null, false]});
        let params = BTreeMap::new();
        assert_eq!(execute_jq(&input, ".", &params).unwrap(), input);
        assert!(matches!(
            execute_jq(&input, ".i", &params),
            Err(Error::JqUnavailable)
        ));
        assert!(matches!(
            execute_jq_with_modules(
                &input,
                ".",
                &params,
                Path::new("."),
                &[PathBuf::from("m.jq")]
            ),
            Err(Error::JqUnavailable)
        ));
    }
}
