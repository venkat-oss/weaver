// SPDX-License-Identifier: Apache-2.0

//! Reject ambiguous YAML integer spellings before delegating decoding to CUE.

use serde_saphyr::granit_parser::{Event, Parser, ScalarStyle};

pub(in crate::registry) fn reject_ambiguous_cue_yaml_numbers(bytes: &[u8]) -> Result<(), String> {
    // The strict key/tag preflight has already validated the UTF-8 input.
    let text = std::str::from_utf8(bytes).map_err(|error| error.to_string())?;
    for event in Parser::new_from_str(text) {
        let (event, span) = event.map_err(|error| error.to_string())?;
        if let Event::Scalar(value, style, _, tag) = event {
            // Quoting forces a string unless the author explicitly chooses
            // numeric tag semantics. Explicit !!str remains textual.
            let numeric = tag.as_ref().map_or(style == ScalarStyle::Plain, |tag| {
                tag.is_yaml_core_schema_tag("int") || tag.is_yaml_core_schema_tag("float")
            });
            let unsigned = value.strip_prefix(['+', '-']).unwrap_or(&value);
            if numeric
                && unsigned.strip_prefix('0').is_some_and(|tail| {
                    tail.bytes().any(|byte| byte.is_ascii_digit())
                        && tail
                            .bytes()
                            .all(|byte| byte.is_ascii_digit() || byte == b'_')
                })
            {
                // CUE can read these spellings as octal or text while the
                // stock decoder can read them as decimal floats. Do not
                // stage the same source with a different value or type.
                return Err(format!(
                    "ambiguous leading-zero YAML integer at {}:{}; use unpadded decimal, or quote text",
                    span.start.line(),
                    span.start.col() + 1
                ));
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::reject_ambiguous_cue_yaml_numbers;

    #[test]
    fn leading_zero_numbers_are_rejected_before_cue() {
        for token in [
            "-0123",
            "+0123",
            "0123",
            "-0_123",
            "01289",
            "00",
            "08",
            "09",
            "!!int \"-0123\"",
            "!!float '-0123'",
        ] {
            let yaml = format!("outer: {{example: [{token}]}}\n");
            let error = reject_ambiguous_cue_yaml_numbers(yaml.as_bytes()).unwrap_err();
            assert!(
                error.contains("ambiguous leading-zero YAML integer at 1:"),
                "{error}"
            );
        }
    }

    #[test]
    fn text_and_unambiguous_numeric_domains_are_not_reclassified() {
        for token in [
            "\"-0123\"",
            "'01289.5'",
            "!!str -0123",
            "0x_",
            "\"0x_\"",
            "01289.5",
            "-123",
            "0o123",
            "0",
            "9223372036854775807",
            "18446744073709551616",
        ] {
            let yaml = format!("outer: {{example: [{token}]}} # -0123\n");
            assert!(
                reject_ambiguous_cue_yaml_numbers(yaml.as_bytes()).is_ok(),
                "{token}"
            );
        }
    }
}
